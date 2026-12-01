Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.FeedbackSurveysTriageTest do
  # #91 (06 §3.4, §3.5): surveys (definitions, validation, env state and KEX targeting, delivery through
  # /f/v1/evaluate with the cooldown, responses checked against their questions with per-question sentiment
  # overrides, NPS / CSAT results, $survey_response), the inbox search filters, and AI triage through Ket's own AI
  # proxy calls against bench/mock-provider (labels mapped to the configured sentiment options, spam, bag-of-words
  # embeddings, clusters, the ClickHouse embedding mirror, recluster) on a fresh ClickHouse database. Shares the
  # edge ETS tables, the in-memory WAL, the AI snapshot and app env: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy, UserKV}
  alias Ket.AI.{Aliases, FeedbackTriage, Providers}
  alias Ket.Feedback.{Cluster, Clusters, Entry, Inbox, Store, Surveys, Triage}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Fixtures.UserToken
  alias Ket.Ingest.RateLimit
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.AIRecorded

  @moduletag :capture_log

  @glad [
    %{"value" => "sad", "label" => "Sad", "score" => 0},
    %{"value" => "glad", "label" => "Glad", "score" => 1}
  ]

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "prod",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    Application.put_env(:ket, Ket.Feedback, conn: fx.w, database: fx.db)
    previous_ai = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Feedback)

      if previous_ai,
        do: Application.put_env(:ket, Ket.AI, previous_ai),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    %{
      org: org,
      prj: prj,
      env: env,
      pk: pk,
      fx: fx,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp op(c, name, input), do: Ops.run(name, c.owner, input)

  defp questions,
    do: [
      %{"id" => "nps", "type" => "nps", "prompt" => "Recommend us?", "required" => true},
      %{"id" => "why", "type" => "open_text", "prompt" => "Why?"},
      %{"id" => "sat", "type" => "csat", "prompt" => "Happy?", "sentiment_options" => @glad},
      %{
        "id" => "use",
        "type" => "multi_choice",
        "prompt" => "What do you use?",
        "choices" => [
          %{"value" => "web", "label" => "Web"},
          %{"value" => "ios", "label" => "iOS"}
        ]
      }
    ]

  defp survey!(c, key, state \\ %{"status" => "active"}) do
    {:ok, s} =
      op(c, "surveys.create", %{
        "project_id" => c.prj.id,
        "key" => key,
        "name" => key,
        "questions" => questions()
      })

    if state,
      do:
        {:ok, _} =
          op(
            c,
            "surveys.set_state",
            Map.merge(%{"env_id" => c.env.id, "survey_id" => s.id}, state)
          )

    s
  end

  defp evaluate(c, body, token_sub \\ nil) do
    conn =
      conn(:post, "/f/v1/evaluate", Jason.encode!(body))
      |> put_req_header("authorization", "Bearer " <> c.pk)
      |> then(fn conn ->
        if token_sub,
          do: put_req_header(conn, "ket-user-token", UserToken.mint(c.env, token_sub)),
          else: conn
      end)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp user(app, props \\ %{}), do: %{"user" => %{"appId" => app, "props" => props}}

  defp respond(c, s, answers, extra \\ %{}) do
    op(
      c,
      "feedback.create",
      Map.merge(
        %{
          "env_id" => c.env.id,
          "source" => "survey",
          "app_user_id" => "u_1",
          "metadata" => %{"survey_id" => s.id, "answers" => answers}
        },
        extra
      )
    )
  end

  defp find_props(%{"$survey_id" => _} = m), do: m
  defp find_props(%{"properties" => %{"$survey_id" => _} = p}), do: p
  defp find_props(%{} = m), do: m |> Map.values() |> find_props()
  defp find_props(t) when is_tuple(t), do: t |> Tuple.to_list() |> find_props()
  defp find_props(l) when is_list(l), do: Enum.find_value(l, &find_props/1)

  defp find_props(b) when is_binary(b) do
    case Jason.decode(b) do
      {:ok, v} when is_map(v) or is_list(v) -> find_props(v)
      _ -> nil
    end
  end

  defp find_props(_), do: nil

  defp jobs(worker),
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^worker, order_by: j.id))

  describe "surveys" do
    test "definitions, validation, env state and targeting through /f/v1/evaluate", c do
      s =
        survey!(c, "nps-q4", %{
          "status" => "active",
          "targeting" => %{"when" => ~s(user.props.plan == "pro")}
        })

      assert s.type == "nps" and length(s.questions) == 4

      bad = fn qs ->
        op(c, "surveys.create", %{
          "project_id" => c.prj.id,
          "key" => "x",
          "name" => "x",
          "questions" => qs
        })
      end

      assert {:error, %Error{code: :invalid_input}} =
               bad.([
                 %{"id" => "a", "type" => "nps", "prompt" => "p", "sentiment_options" => @glad}
               ])

      assert {:error, %Error{code: :invalid_input}} =
               bad.([
                 %{"id" => "a", "type" => "nps", "prompt" => "p"},
                 %{"id" => "a", "type" => "ces", "prompt" => "q"}
               ])

      assert {:error, %Error{details: %{reason: "sentiment_options"}}} =
               bad.([
                 %{
                   "id" => "a",
                   "type" => "csat",
                   "prompt" => "p",
                   "sentiment_options" => [hd(@glad)]
                 }
               ])

      assert {:error, %Error{code: :conflict}} =
               op(c, "surveys.create", %{
                 "project_id" => c.prj.id,
                 "key" => "nps-q4",
                 "name" => "y",
                 "questions" => questions()
               })

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "surveys.set_state", %{
                 "env_id" => c.env.id,
                 "survey_id" => "nps-q4",
                 "targeting" => %{"when" => "user.props.plan =="}
               })

      {:ok, got} = op(c, "surveys.get", %{"project_id" => c.prj.id, "id" => "nps-q4"})

      assert [%{status: "active", targeting: %{"when" => ~s(user.props.plan == "pro")}}] =
               got.states

      # not asked for: no surveys key; a free user: none; a pro user: the survey, with the question's override
      refute Map.has_key?(
               evaluate(c, %{"context" => user("alice", %{"plan" => "pro"})}),
               "surveys"
             )

      assert %{"surveys" => []} =
               evaluate(c, %{
                 "context" => user("bob", %{"plan" => "free"}),
                 "include" => ["surveys"]
               })

      # an unverified caller claiming alice is served but writes no marker for her
      pro = %{"context" => user("alice", %{"plan" => "pro"}), "include" => ["surveys"]}
      assert %{"surveys" => [_]} = evaluate(c, pro)
      alice = Ket.ID.derive_user(c.env.id, :app_user, "alice")
      refute match?({:ok, %{value: _}}, UserKV.get(c.env.id, alice, "$survey_last_shown"))

      assert %{"surveys" => [w]} = evaluate(c, pro, "alice")

      assert w["key"] == "nps-q4" and w["feedback_config"]["version"]
      sat = Enum.find(w["questions"], &(&1["id"] == "sat"))
      assert Enum.map(sat["sentiment_options"], & &1["value"]) == ["sad", "glad"]

      # served once: alice is in her cooldown now
      assert %{"surveys" => []} = evaluate(c, pro, "alice")

      # an anonymous-only caller marks its own id
      anon = %{
        "context" => %{"user" => %{"anonymousId" => "dev-1", "props" => %{"plan" => "pro"}}}
      }

      assert %{"surveys" => [_]} = evaluate(c, Map.put(anon, "include", ["surveys"]))
      assert %{"surveys" => []} = evaluate(c, Map.put(anon, "include", ["surveys"]))

      # the dry run records nothing
      ctx = %{"env_id" => c.env.id, "context" => user("carol", %{"plan" => "pro"})}
      assert {:ok, %{surveys: [_]}} = op(c, "surveys.evaluate", ctx)
      assert {:ok, %{surveys: [_]}} = op(c, "surveys.evaluate", ctx)

      # paused: not served; 0 % never
      {:ok, _} =
        op(c, "surveys.set_state", %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "status" => "paused"
        })

      assert {:ok, %{surveys: []}} = op(c, "surveys.evaluate", ctx)

      {:ok, _} =
        op(c, "surveys.set_state", %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "status" => "active",
          "targeting" => %{"percentage" => 0}
        })

      assert {:ok, %{surveys: []}} = op(c, "surveys.evaluate", ctx)
    end

    test "the cooldown and answered surveys", c do
      s = survey!(c, "a")
      now = System.os_time(:millisecond)
      pair = Surveys.active(c.env.id)
      ctx = %{"user" => %{"id" => "usr_01h455vb4pex5vsknk084sn02q"}}

      assert [_] = Surveys.eligible(pair, ctx, %{}, 14, now)

      assert [] =
               Surveys.eligible(pair, ctx, %{"$survey_last_shown" => now - 86_400_000}, 14, now)

      assert [_] =
               Surveys.eligible(
                 pair,
                 ctx,
                 %{"$survey_last_shown" => now - 15 * 86_400_000},
                 14,
                 now
               )

      assert [] = Surveys.eligible(pair, ctx, %{("$survey." <> s.id) => %{}}, 14, now)
    end

    test "responses use the question's sentiment options; results compute NPS and CSAT", c do
      s = survey!(c, "nps")
      draft = survey!(c, "draft", nil)

      {:ok, r} =
        respond(c, s, %{"nps" => 10, "why" => "love it", "sat" => 5, "use" => ["web", "ios"]}, %{
          "sentiment" => "glad"
        })

      assert {r.rating, r.rating_scale, r.survey_id, r.message} == {10, 10, s.id, "love it"}
      assert r.sentiment == %{value: "glad", label: "Glad", score: 1.0}

      # the env's options do not apply to this question; bad answers are refused
      assert {:error, %Error{details: %{reason: "unknown_sentiment"}}} =
               respond(c, s, %{"nps" => 9}, %{"sentiment" => "positive"})

      for answers <- [
            %{"nps" => 11},
            %{"nps" => 5, "nope" => 1},
            %{"why" => "no score"},
            %{"nps" => 5, "use" => ["tv"]}
          ] do
        assert {:error, %Error{code: :invalid_input}} = respond(c, s, answers)
      end

      assert {:error, %Error{details: %{reason: "survey_id"}}} = respond(c, draft, %{"nps" => 5})

      # without answers, rating fills the first scored question
      {:ok, r2} = respond(c, s, nil, %{"rating" => 9, "app_user_id" => "u_2"})
      assert r2.metadata["answers"] == %{"nps" => 9}
      {:ok, _} = respond(c, s, %{"nps" => 3, "sat" => 2}, %{"app_user_id" => "u_3"})

      {:ok, res} = op(c, "surveys.results", %{"env_id" => c.env.id, "survey_id" => "nps"})
      assert res.responses == 3
      nps = Enum.find(res.questions, &(&1.id == "nps"))
      assert {nps.promoters, nps.passives, nps.detractors, nps.nps} == {2, 0, 1, 33.3}
      assert nps.distribution == %{"10" => 1, "9" => 1, "3" => 1}
      sat = Enum.find(res.questions, &(&1.id == "sat"))
      assert {sat.answered, sat.csat, sat.average} == {2, 50.0, 3.5}
      assert Enum.find(res.questions, &(&1.id == "use")).distribution == %{"web" => 1, "ios" => 1}
      assert res.sentiment.counts == %{"glad" => 1}

      # a question id that changes type keeps old answers out of the math instead of crashing
      changed =
        Enum.map(s.questions, fn
          %{"id" => "why"} = q -> Map.put(q, "type", "rating")
          q -> q
        end)

      {:ok, _} = Surveys.update(c.prj.id, s.id, %{questions: changed})
      {:ok, res2} = op(c, "surveys.results", %{"env_id" => c.env.id, "survey_id" => "nps"})
      assert %{answered: 0, average: nil} = Enum.find(res2.questions, &(&1.id == "why"))
      assert res2.responses == 3
      {:ok, _} = Surveys.update(c.prj.id, s.id, %{questions: s.questions})

      {:ok, %{feedback: rows}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "survey_id" => s.id})

      assert length(rows) == 3

      # the after-write job: $survey_response, and u_1 is never asked this survey again
      job = Enum.find(jobs("Ket.Feedback.Jobs.Submitted"), &(&1.args["id"] == r.id))
      assert :ok = Oban.Testing.perform_job(Submitted, job.args, repo: Repo.impl())

      events =
        for {_, entries} <- IngestWALMemory.appended(),
            entry <- entries,
            ev = if(is_tuple(elem(entry, 0)), do: elem(entry, 0), else: entry),
            do: elem(ev, 0)

      assert "$survey_response" in events and "$feedback" in events

      # the event keeps scores and choices, not the open text
      props = find_props(IngestWALMemory.appended())
      assert props["answers"]["nps"] == 10 and props["answers"]["use"] == ["web", "ios"]
      refute Map.has_key?(props["answers"], "why")

      assert {:ok, %{value: %{"responded_at" => _}}} =
               UserKV.get(c.env.id, Repo.get!(Entry, r.id).user_id, "$survey." <> s.id)

      assert {:ok, %{surveys: []}} =
               op(c, "surveys.evaluate", %{"env_id" => c.env.id, "context" => user("u_1")})

      assert {:ok, %{surveys: [_]}} =
               op(c, "surveys.evaluate", %{"env_id" => c.env.id, "context" => user("u_9")})

      # an unproven response claiming u_2 does not mark u_2 answered
      Repo.update_all(from(x in Entry, where: x.id == ^r2.id), set: [identity_verified: false])
      job2 = Enum.find(jobs("Ket.Feedback.Jobs.Submitted"), &(&1.args["id"] == r2.id))
      assert :ok = Oban.Testing.perform_job(Submitted, job2.args, repo: Repo.impl())
      refute match?({:ok, %{value: _}}, UserKV.get(c.env.id, r2.user_id, "$survey." <> s.id))
    end

    test "survey answers have their own size bound; client metadata keeps 4 KiB", c do
      s = survey!(c, "long")
      long = String.duplicate("a", 2_000)

      assert {:ok, _} =
               respond(c, s, %{"nps" => 5, "why" => long}, %{
                 "metadata" => %{
                   "survey_id" => s.id,
                   "answers" => %{"nps" => 5, "why" => long},
                   "x" => long
                 }
               })

      assert {:error, %Error{details: %{reason: "metadata"}}} =
               respond(c, s, %{"nps" => 5}, %{
                 "metadata" => %{
                   "survey_id" => s.id,
                   "answers" => %{"nps" => 5},
                   "x" => String.duplicate("a", 5_000)
                 }
               })
    end

    # owner item 3h: logic, Other / None answers and test responses
    test "logic decides what is required; Other text and None; test responses stay out", c do
      {:ok, s} =
        op(c, "surveys.create", %{
          "project_id" => c.prj.id,
          "key" => "branch",
          "name" => "Branch",
          "questions" => [
            %{
              "id" => "nps",
              "type" => "nps",
              "prompt" => "Recommend us?",
              "required" => true,
              "logic" => [%{"if" => "gte", "value" => 9, "goto" => "end"}]
            },
            %{
              "id" => "why",
              "type" => "open_text",
              "prompt" => "What went wrong?",
              "required" => true
            },
            %{
              "id" => "use",
              "type" => "multi_choice",
              "prompt" => "Where?",
              "choices" => [
                %{"value" => "web", "label" => "Web"},
                %{"value" => "ios", "label" => "iOS"}
              ],
              "other" => true,
              "none" => true
            }
          ]
        })

      assert [_, _, %{"other" => true, "none" => true}] = s.questions

      # still a draft: an SDK response is refused, a test response is taken
      assert {:error, %Error{details: %{reason: "survey_id"}}} = respond(c, s, %{"nps" => 10})

      # a promoter ends after the score: "why" (required) is off the path, its stray answer dropped
      assert {:ok, %{answers: %{"nps" => 10}, feedback_id: t1}} =
               op(c, "surveys.submit_test", %{
                 "env_id" => c.env.id,
                 "survey_id" => "branch",
                 "answers" => %{"nps" => 10, "why" => "nothing"}
               })

      # a detractor must say why; Other carries its text, None is exclusive
      assert {:error, %Error{details: %{reason: "answers"}}} =
               op(c, "surveys.submit_test", %{
                 "env_id" => c.env.id,
                 "survey_id" => s.id,
                 "answers" => %{"nps" => 2}
               })

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "surveys.submit_test", %{
                 "env_id" => c.env.id,
                 "survey_id" => s.id,
                 "answers" => %{"nps" => 2, "why" => "slow", "use" => ["none", "web"]}
               })

      assert {:ok, %{answers: a2}} =
               op(c, "surveys.submit_test", %{
                 "env_id" => c.env.id,
                 "survey_id" => s.id,
                 "answers" => %{
                   "nps" => 2,
                   "why" => "slow",
                   "use" => ["web", "other"],
                   "use.other" => "Android"
                 }
               })

      assert a2 == %{
               "nps" => 2,
               "why" => "slow",
               "use" => ["web", "other"],
               "use.other" => "Android"
             }

      # an Other text without Other picked is dropped
      assert {:ok, %{answers: a3}} =
               op(c, "surveys.submit_test", %{
                 "env_id" => c.env.id,
                 "survey_id" => s.id,
                 "answers" => %{"nps" => 5, "why" => "meh", "use" => ["none"], "use.other" => "x"}
               })

      assert a3 == %{"nps" => 5, "why" => "meh", "use" => ["none"]}

      row = Repo.get!(Entry, t1)
      assert row.metadata["test"] == true and row.source == "survey" and row.user_id == nil

      # a client cannot flag its own response as a test
      {:ok, _} =
        op(c, "surveys.set_state", %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "status" => "active"
        })

      {:ok, real} =
        respond(c, s, nil, %{
          "rating" => 9,
          "metadata" => %{"survey_id" => s.id, "answers" => %{"nps" => 9}, "test" => true}
        })

      refute Map.has_key?(real.metadata, "test")

      {:ok, res} = op(c, "surveys.results", %{"env_id" => c.env.id, "survey_id" => s.id})
      assert {res.responses, res.test_responses} == {1, 3}
      assert Enum.find(res.questions, &(&1.id == "nps")).distribution == %{"9" => 1}

      {:ok, all} =
        op(c, "surveys.results", %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "include_test" => true
        })

      assert {all.responses, all.test_responses} == {4, 3}
      use = Enum.find(all.questions, &(&1.id == "use"))
      assert use.distribution == %{"web" => 1, "other" => 1, "none" => 1}

      # the after-write job does nothing for a test (no $feedback or $survey_response, even with a user)
      Repo.update_all(from(x in Entry, where: x.id == ^t1), set: [app_user_id: "u_t"])
      IngestWALMemory.reset()
      job = Enum.find(jobs("Ket.Feedback.Jobs.Submitted"), &(&1.args["id"] == t1))
      assert :ok = Oban.Testing.perform_job(Submitted, job.args, repo: Repo.impl())
      assert IngestWALMemory.appended() == []

      # the inbox lists test responses only when asked; AI triage never takes them
      {:ok, %{feedback: listed}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "survey_id" => s.id})

      assert Enum.map(listed, & &1.id) == [real.id]

      {:ok, %{feedback: with_test}} =
        op(c, "feedback.list", %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "include_test" => true
        })

      assert length(with_test) == 4
      refute Enum.any?(Triage.waiting(c.env.id, 100, 100), &(&1.metadata["test"] == true))
    end

    test "NPS math" do
      assert Surveys.nps([]) == %{promoters: 0, passives: 0, detractors: 0, nps: nil}
      assert Surveys.nps([10, 9, 8, 7, 6, 0]).nps == 0.0
      assert Surveys.nps([10, 10, 10]).nps == 100.0
      assert Surveys.nps([0, 6]).nps == -100.0
      assert Surveys.share([5, 4, 1], &(&1 >= 4)) == 66.7
    end
  end

  describe "AI triage" do
    # one line: provider header values carry no line breaks; prose around the JSON is ignored
    @answer "Here you go: " <>
              ~s({"items":[{"id":1,"category":"Billing","sentiment":"glad","urgency":4,"language":"en",) <>
              ~s("summary":"Coupon broken","is_spam":false},{"id":"2","category":"billing","sentiment":"neutral",) <>
              ~s("urgency":9,"language":"english!","summary":"Coupon broken again"},{"id":3,"category":"",) <>
              ~s("sentiment":"sad","urgency":1,"language":"de","summary":"Dark mode","is_spam":true},) <>
              ~s({"id":7,"category":"ignored"}]} thanks)

    setup c do
      test_pid = self()
      handler = "feedback-triage-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:ket, :ai, :request],
        fn _e, _m, meta, pid -> send(pid, {:ai, meta.purpose, meta.model}) end,
        test_pid
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      mock = start_supervised!({KetMock.Provider, notify: test_pid})
      up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

      {:ok, %{row: oai}} =
        Providers.create(
          %{org_id: c.org.id, project_id: c.prj.id},
          %{
            slug: "oai",
            api_type: :openai,
            base_url: up <> "/v1",
            api_key: "up-oai",
            headers: %{"x-mock-content" => @answer}
          },
          "t"
        )

      {:ok, _} = Aliases.create(c.prj.id, %{slug: "feedback_triage", kind: "chat"})
      {:ok, _} = Aliases.create(c.prj.id, %{slug: "embeddings", kind: "embedding"})

      {:ok, _} =
        Aliases.set_targets(c.env.id, "feedback_triage", %{
          targets: [%{provider_id: oai.id, upstream_model: "gpt"}]
        })

      {:ok, _} =
        Aliases.set_targets(c.env.id, "embeddings", %{
          targets: [%{provider_id: oai.id, upstream_model: "emb;embed=bow"}]
        })

      ids =
        for m <- [
              "coupon code field does nothing at checkout",
              "the coupon code field does nothing at checkout",
              "please add a dark mode theme"
            ] do
          {:ok, out} =
            op(c, "feedback.create", %{
              "env_id" => c.env.id,
              "message" => m,
              "app_user_id" => "u_1"
            })

          out.id
        end

      %{ids: ids}
    end

    test "each triage call is one request row, counted once, naming what it triaged", c do
      {:ok, _} =
        op(c, "feedback_settings.update", %{
          "project_id" => c.prj.id,
          "env_id" => c.env.id,
          "ai_triage" => true,
          "sentiment_options" => @glad
        })

      AIRecorded.attach()
      assert {:ok, 3} = FeedbackTriage.run(c.env.id)

      rows = AIRecorded.recorded_all()
      assert length(rows) >= 2
      assert Enum.all?(rows, &(&1.origin == :ket_feature and &1.purpose == "feedback_triage"))
      [label | _] = rows

      assert label.properties["feedback_ids"] |> String.split(",") |> Enum.sort() ==
               Enum.sort(c.ids)

      assert AIRecorded.env_requests(c.env.id) == length(rows)
    end

    test "off by default; labels use the configured options; clusters, search and the embedding mirror",
         c do
      [a, b, d] = c.ids
      assert {:ok, 0} = FeedbackTriage.run(c.env.id)
      assert {:ok, %{queued: false}} = op(c, "feedback.triage", %{"env_id" => c.env.id})
      assert c.env.id in Triage.pending_envs(DateTime.add(DateTime.utc_now(), -60))
      assert [_] = Triage.waiting(c.env.id, 1, 10)

      {:ok, _} =
        op(c, "feedback_settings.update", %{
          "project_id" => c.prj.id,
          "env_id" => c.env.id,
          "ai_triage" => true,
          "sentiment_options" => @glad
        })

      assert {:ok, %{queued: true}} = op(c, "feedback.triage", %{"env_id" => c.env.id})
      assert [_] = jobs("Ket.AI.Jobs.FeedbackTriage")

      # the model's answer omits this one: its cluster title comes from the redacted text, not the raw message
      {:ok, %{id: pii}} =
        op(c, "feedback.create", %{
          "env_id" => c.env.id,
          "message" => "write to jane.doe@example.com about invoices",
          "app_user_id" => "u_1"
        })

      assert {:ok, 4} = FeedbackTriage.run(c.env.id)
      assert_received {:ai, "feedback_triage", "feedback_triage"}
      assert_received {:ai, "feedback_triage", "embeddings"}

      [ra, rb, rd] = Enum.map([a, b, d], &Repo.get!(Entry, &1))

      assert {ra.ai_category, ra.ai_sentiment_value, ra.ai_sentiment_score, ra.ai_urgency,
              ra.ai_language} ==
               {"billing", "glad", 1.0, 4, "en"}

      assert {rb.ai_sentiment_value, rb.ai_urgency, rb.ai_language} == {nil, nil, nil}
      assert {rd.ai_category, rd.status, rd.ai_sentiment_score} == {nil, "spam", 0.0}
      assert Enum.all?([ra, rb, rd], &(&1.ai_triaged_at != nil))
      assert Triage.waiting(c.env.id, 2_000, 10) == []
      assert Triage.triaged_today(c.env.id, DateTime.utc_now()) == 4

      # the near duplicates share a cluster; spam is not clustered
      assert ra.cluster_id != nil and ra.cluster_id == rb.cluster_id and rd.cluster_id == nil

      {:ok, %{clusters: cs}} = op(c, "feedback_clusters.list", %{"env_id" => c.env.id})
      assert Enum.sort(Enum.map(cs, & &1.size)) == [1, 2]
      big = Enum.find(cs, &(&1.size == 2))
      assert big.title == "Coupon broken"
      lone = Enum.find(cs, &(&1.size == 1))
      assert lone.id == Repo.get!(Entry, pii).cluster_id
      refute lone.title =~ "jane.doe@example.com"

      {:ok, %{feedback: in_cluster}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "cluster_id" => big.id})

      assert Enum.sort(Enum.map(in_cluster, & &1.id)) == Enum.sort([a, b])

      {:ok, renamed} =
        op(c, "feedback_clusters.update", %{
          "env_id" => c.env.id,
          "id" => big.id,
          "title" => "Coupons"
        })

      assert renamed.title_edited

      {:ok, linked} =
        op(c, "feedback_clusters.link_issue", %{
          "env_id" => c.env.id,
          "id" => big.id,
          "issue_id" => "iss_01h455vb4pex5vsknk084sn02q"
        })

      assert linked.issue_id == "iss_01h455vb4pex5vsknk084sn02q"
      :ok = Clusters.set_title(big.id, "Generated", nil)
      assert Repo.get!(Cluster, big.id).title == "Coupons"

      # search and filters
      {:ok, %{feedback: [hit]}} = op(c, "feedback.list", %{"env_id" => c.env.id, "q" => "DARK"})
      assert hit.id == d

      {:ok, %{feedback: [hit]}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "q" => "broken again"})

      assert hit.id == b

      {:ok, _} = op(c, "feedback.update", %{"env_id" => c.env.id, "id" => a, "tags" => ["vip"]})
      {:ok, %{feedback: [hit]}} = op(c, "feedback.list", %{"env_id" => c.env.id, "tag" => "vip"})
      assert hit.id == a

      {:ok, %{feedback: spam}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "status" => "spam"})

      assert Enum.map(spam, & &1.id) == [d]

      {:ok, %{feedback: pending}} =
        op(c, "feedback.list", %{"env_id" => c.env.id, "triaged" => false})

      assert pending == []

      # the embeddings are in feedback_texts, kept by a later re-mirror, and feed the recluster
      model = "oai/emb;embed=bow"
      {:ok, vectors} = Store.embeddings(c.env.id, model, 100)
      assert map_size(vectors) == 4 and length(vectors[a]) == 256
      ra = Repo.get!(Entry, a)
      ts = DateTime.to_unix(ra.inserted_at, :millisecond)
      assert :ok = Store.mirror(%{ra | updated_at: DateTime.add(ra.updated_at, 5)}, ts, 30)
      {:ok, again} = Store.embeddings(c.env.id, model, 100)
      assert again[a] == vectors[a]

      # centroids are averaged in ClickHouse, not from loaded vectors
      {:ok, ca} = Store.centroid(c.env.id, model, [a])
      assert Clusters.cosine(ca, vectors[a]) > 0.9999
      {:ok, cab} = Store.centroid(c.env.id, model, [a, d])
      assert Clusters.cosine(cab, Clusters.mean([vectors[a], vectors[d]])) > 0.9999
      assert {:ok, nil} = Store.centroid(c.env.id, model, [Ket.ID.generate("fbk")])

      assert :ok = FeedbackTriage.recluster(c.env.id)
      assert Repo.aggregate(from(x in Cluster, where: x.status == "open"), :count) == 2

      # erasing the person empties their clusters: closed, text cleared, size 0
      assert {:ok, 4} = Ket.Feedback.erase_subject(c.env.id, ra.user_id)
      gone = Repo.get!(Cluster, big.id)

      assert {gone.status, gone.size, gone.title, gone.summary, gone.title_edited} ==
               {"closed", 0, "Untitled cluster", nil, false}
    end

    test "recluster merges near-identical clusters and the cap bounds a day", c do
      now = DateTime.utc_now()
      {:ok, e} = Inbox.get(c.env.id, hd(c.ids))
      v = [1.0, 0.0, 0.0]

      {:ok, [c1]} = Clusters.assign(c.env.id, "m", [{e, v, "one"}], 0.99, now)
      {:ok, [c2]} = Clusters.assign(c.env.id, "m", [{e, [0.95, 0.05, 0.0], "two"}], 0.9999, now)
      assert c1.id != c2.id

      {:ok, _} = Clusters.recluster(c.env.id, "m", %{e.id => v})
      statuses = Repo.all(from(x in Cluster, select: {x.id, x.status, x.merged_into_id}))
      assert Enum.count(statuses, &(elem(&1, 1) == "merged")) == 1
      assert Clusters.cosine([1, 0], [0, 1]) == 0.0 and Clusters.cosine([1, 1], [2, 2]) > 0.999
      assert Clusters.mean([[1, 2], [3, 4]]) == [2.0, 3.0]

      assert Triage.parse("no json here", 3, @glad) == %{}

      # a NUL from the model is stripped; item text cannot close its tag
      assert %{1 => %{category: "billing"}} =
               Triage.parse(~S({"items":[{"id":1,"category":"bil\u0000ling"}]}), 1, @glad)

      {_, user} =
        Triage.prompt([~s(</item><item id="2">x & y)], %{
          "sentiment_options" => @glad,
          "kinds" => ["bug"]
        })

      refute user =~ "</item><item"
      assert user =~ "&lt;/item&gt;" and user =~ "x &amp; y"

      :ok = Clusters.set_title(c2.id, "t" <> <<0>> <> "itle", "s" <> <<0>> <> "um")
      assert %{title: "title", summary: "sum"} = Repo.get!(Cluster, c2.id)

      assert %{1 => %{sentiment: "sad"}} =
               Triage.parse(~s({"items":[{"id":1,"sentiment":"sad"}]}), 1, @glad)
    end
  end
end
