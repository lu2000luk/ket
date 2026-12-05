defmodule Ket.AI.EvalsTest do
  # AI evals rows and local scoring (04 §15.3, #168): dataset items and their CSV / JSONL import, evaluator kinds and
  # their config checks, the local scorers, run creation and cancel, online evals in the snapshot and sampling, the
  # unmapped ket.judge alias. Provider calls and ClickHouse rows are KetWeb.AIEvalsTest. Oban is node-global.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.AI.{Aliases, Evals, Providers, Snapshot}
  alias Ket.AI.Evals.Runner
  alias Ket.AI.Evals.Scorer
  alias Ket.AI.Jobs.OnlineEval
  alias Ket.Tenancy.{Member, Membership}

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    %{
      org: org,
      p: p,
      env: env,
      actor: actor,
      target: %{org_id: org.id, project_id: p.id, env_id: env.id}
    }
  end

  defp run(c, op, params), do: Ops.run(op, c.actor, params)

  defp evaluator(c, slug, kind, config) do
    {:ok, e} =
      run(c, "ai_evaluators.create", %{
        "project_id" => c.p.id,
        "slug" => slug,
        "kind" => kind,
        "config" => config
      })

    e
  end

  defp score(kind, config, subject) do
    e = %{id: "evl_x", slug: "x", name: "x", kind: kind, config: config}
    Scorer.score(e, Map.merge(%{output: "", expected: nil}, subject), %{env_id: nil, snap: %{}})
  end

  describe "datasets and items" do
    test "CRUD, items as JSON, slug rules and limits", c do
      assert {:ok, d} =
               run(c, "ai_eval_datasets.create", %{
                 "project_id" => c.p.id,
                 "slug" => "tickets",
                 "items" => [
                   %{"input" => "hi", "expected" => "hello"},
                   %{
                     "messages" => [%{"role" => "user", "content" => "a"}],
                     "metadata" => %{"k" => 1}
                   },
                   %{"variables" => %{"ticket" => "x"}, "expected" => %{"json" => true}}
                 ]
               })

      assert d.item_count == 3 and d.name == "tickets"

      assert {:error, %{code: :conflict}} =
               run(c, "ai_eval_datasets.create", %{"project_id" => c.p.id, "slug" => "tickets"})

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_datasets.create", %{"project_id" => c.p.id, "slug" => "Bad Slug"})

      {:ok, %{items: items, next: nil}} =
        run(c, "ai_eval_datasets.list_items", %{"project_id" => c.p.id, "dataset" => "tickets"})

      assert [
               %{
                 input: %{"messages" => [%{"role" => "user", "content" => "hi"}]},
                 expected: "hello"
               },
               %{metadata: %{"k" => 1}, expected: nil},
               %{input: %{"variables" => %{"ticket" => "x"}}, expected: ~s({"json":true})}
             ] = items

      for bad <- [
            %{},
            %{"messages" => "x"},
            %{"input" => "a", "metadata" => [1]},
            %{"variables" => 3}
          ] do
        assert {:error, %{code: :invalid_input}} =
                 run(c, "ai_eval_datasets.add_items", %{
                   "project_id" => c.p.id,
                   "dataset" => d.id,
                   "items" => [bad]
                 }),
               inspect(bad)
      end

      big = %{"input" => String.duplicate("a", 70_000)}

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_datasets.add_items", %{
                 "project_id" => c.p.id,
                 "dataset" => "tickets",
                 "items" => [big]
               })

      assert {:ok, %{deleted: 1, dataset: %{item_count: 2}}} =
               run(c, "ai_eval_datasets.delete_items", %{
                 "project_id" => c.p.id,
                 "dataset" => "tickets",
                 "item_ids" => [hd(items).id, "dsi_nope"]
               })

      assert {:ok, %{name: "Tickets"}} =
               run(c, "ai_eval_datasets.update", %{
                 "project_id" => c.p.id,
                 "dataset" => "tickets",
                 "name" => "Tickets"
               })

      assert {:ok, %{datasets: [%{slug: "tickets"}]}} =
               run(c, "ai_eval_datasets.list", %{"project_id" => c.p.id})

      assert {:ok, _} =
               run(c, "ai_eval_datasets.delete", %{"project_id" => c.p.id, "dataset" => "tickets"})

      assert {:error, %{code: :not_found}} =
               run(c, "ai_eval_datasets.get", %{"project_id" => c.p.id, "dataset" => "tickets"})

      # the slug is free again
      assert {:ok, %{item_count: 0}} =
               run(c, "ai_eval_datasets.create", %{"project_id" => c.p.id, "slug" => "tickets"})
    end

    test "CSV (quotes, line breaks, extra columns as variables) and JSONL import", c do
      {:ok, _} = Evals.create_dataset(c.p.id, %{slug: "d"})

      csv = """
      input,expected,ticket,metadata
      "Say ""hi\""","hi",,
      "two
      lines",,T-1,"{""lang"":""en""}"
      """

      assert {:ok, %{item_ids: [_, _], dataset: %{item_count: 2}}} =
               run(c, "ai_eval_datasets.import", %{
                 "project_id" => c.p.id,
                 "dataset" => "d",
                 "format" => "csv",
                 "data" => csv
               })

      {:ok, {_, {[a, b], nil}}} = Evals.list_items(c.p.id, "d", [])
      assert a.input == %{"messages" => [%{"role" => "user", "content" => ~s(Say "hi")}]}
      assert a.expected == "hi" and a.source == "csv"
      assert b.input["messages"] == [%{"role" => "user", "content" => "two\nlines"}]
      assert b.input["variables"] == %{"ticket" => "T-1"} and b.metadata == %{"lang" => "en"}

      assert {:error, %{code: :invalid_input, message: msg}} =
               Evals.import_items(c.p.id, "d", "csv", "input,expected\nonly-one\n")

      assert msg =~ "row 2"

      assert {:error, %{code: :invalid_input}} =
               Evals.import_items(c.p.id, "d", "csv", "input\n\"open")

      jsonl = ~s({"input": "a", "expected": "b"}\n\n{"variables": {"x": 1}}\n)
      assert {:ok, {%{item_count: 4}, [_, _]}} = Evals.import_items(c.p.id, "d", "jsonl", jsonl)

      assert {:error, %{message: "line 2 is not a JSON object"}} =
               Evals.import_items(c.p.id, "d", "jsonl", "{}\n[1]")

      assert {:error, _} = Evals.import_items(c.p.id, "d", "xml", "<a/>")
    end
  end

  describe "evaluators" do
    test "config checks per kind", c do
      bad = [
        {"regex", %{}},
        {"regex", %{"pattern" => "("}},
        {"contains", %{"values" => [1]}},
        {"contains", %{"mode" => "some"}},
        {"json_schema", %{"schema" => %{"oops" => 1}}},
        {"llm_judge", %{}},
        {"llm_judge",
         %{
           "rubric" => "r",
           "labels" => [%{"label" => "a", "score" => 2}, %{"label" => "b", "score" => 0}]
         }},
        {"llm_judge", %{"rubric" => "r", "pass_threshold" => 3}},
        {"nope", %{}}
      ]

      for {kind, config} <- bad do
        assert {:error, %{code: :invalid_input}} =
                 run(c, "ai_evaluators.create", %{
                   "project_id" => c.p.id,
                   "slug" => "e",
                   "kind" => kind,
                   "config" => config
                 }),
               inspect({kind, config})
      end

      e = evaluator(c, "e", "regex", %{"pattern" => "^ok"})
      assert e.kind == "regex" and e.config == %{"pattern" => "^ok"}

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_evaluators.update", %{
                 "project_id" => c.p.id,
                 "evaluator" => "e",
                 "config" => %{}
               })

      assert {:ok, %{kind: "exact", config: %{}}} =
               run(c, "ai_evaluators.update", %{
                 "project_id" => c.p.id,
                 "evaluator" => "e",
                 "kind" => "exact",
                 "config" => %{}
               })

      assert {:ok, %{evaluators: [%{slug: "e"}]}} =
               run(c, "ai_evaluators.list", %{"project_id" => c.p.id})

      assert {:ok, _} =
               run(c, "ai_evaluators.delete", %{"project_id" => c.p.id, "evaluator" => e.id})

      assert {:ok, %{evaluators: []}} = run(c, "ai_evaluators.list", %{"project_id" => c.p.id})
    end

    test "local scorers" do
      assert %{score: 1.0, passed: true} =
               score("exact", %{}, %{output: " Hi \n", expected: "Hi"})

      assert %{score: +0.0, passed: false} =
               score("exact", %{"trim" => false}, %{output: "Hi ", expected: "Hi"})

      assert %{passed: true} =
               score("exact", %{"case_sensitive" => false}, %{output: "HI", expected: "hi"})

      assert %{score: nil, error: "no expected output"} = score("exact", %{}, %{output: "x"})
      assert %{passed: true} = score("exact", %{"expected" => "x"}, %{output: "x"})

      assert %{passed: true} = score("regex", %{"pattern" => "^\\d+$"}, %{output: "123"})
      assert %{passed: false} = score("regex", %{"pattern" => "^\\d+$"}, %{output: "12a"})

      assert %{passed: true} =
               score(
                 "regex",
                 %{"pattern" => "sorry", "negate" => true, "case_insensitive" => true},
                 %{output: "Fine"}
               )

      assert %{passed: false} =
               score(
                 "regex",
                 %{"pattern" => "sorry", "negate" => true, "case_insensitive" => true},
                 %{output: "SORRY"}
               )

      # a pathological pattern hits the match limit: an error, not a negated pass
      assert %{passed: nil, error: "the pattern hit its match limit"} =
               score(
                 "regex",
                 %{"pattern" => "(a|aa)+$", "negate" => true},
                 %{output: String.duplicate("a", 50) <> "!"}
               )

      # the judged output survives a long input, cut UTF-8-safe
      long = Scorer.judge_input(%{input_text: String.duplicate("é", 20_000), output: "ANSWER"})
      assert long =~ "## Output to judge\nANSWER" and long =~ "[truncated]"
      assert byte_size(long) <= 15_000 and String.valid?(long)

      big =
        Scorer.judge_input(%{
          input_text: "q",
          expected: "e",
          output: String.duplicate("o", 40_000)
        })

      assert big =~ "## Input\nq" and big =~ "## Expected output\ne" and byte_size(big) <= 15_000

      assert %{score: 0.5, passed: false, reason: "1 of 2 values found"} =
               score("contains", %{"values" => ["Paris", "France"]}, %{output: "paris is nice"})

      assert %{passed: true} =
               score("contains", %{"values" => ["Paris", "France"], "mode" => "any"}, %{
                 output: "paris"
               })

      assert %{passed: false} =
               score("contains", %{"values" => ["Paris"], "case_sensitive" => true}, %{
                 output: "paris"
               })

      assert %{passed: true} =
               score("contains", %{}, %{output: "the answer is 42.", expected: "42"})

      schema = %{
        "type" => "object",
        "properties" => %{"n" => %{"type" => "integer"}},
        "required" => ["n"]
      }

      assert %{passed: true} =
               score("json_schema", %{"schema" => schema}, %{output: "```json\n{\"n\": 3}\n```"})

      assert %{passed: false, reason: r} =
               score("json_schema", %{"schema" => schema}, %{output: ~s({"n": "x"})})

      assert r =~ "n"

      assert %{passed: false, reason: "the output is not JSON"} =
               score("json_schema", %{"schema" => schema}, %{output: "nope"})

      # no ai.eval.score handler (no dispatcher registry in this test): an error, not a crash
      assert %{score: nil, error: msg} = score("script", %{}, %{output: "x"})
      assert is_binary(msg)
    end

    test "ai_evals.score scores one output with the local kinds", c do
      evaluator(c, "exact", "exact", %{})
      evaluator(c, "digits", "regex", %{"pattern" => "\\d"})

      assert {:ok,
              %{
                scores: [
                  %{kind: "exact", passed: true, score: 1.0},
                  %{kind: "regex", passed: false}
                ]
              }} =
               run(c, "ai_evals.score", %{
                 "env_id" => c.env.id,
                 "evaluators" => ["exact", "digits"],
                 "output" => "yes",
                 "expected" => "yes"
               })

      assert {:error, %{code: :not_found}} =
               run(c, "ai_evals.score", %{
                 "env_id" => c.env.id,
                 "evaluators" => ["missing"],
                 "output" => "x"
               })
    end
  end

  describe "runs and online evals" do
    test "run creation validates and enqueues; cancel", c do
      {:ok, d} = Evals.create_dataset(c.p.id, %{slug: "d"})
      {:ok, _} = Evals.add_items(c.p.id, "d", [%{"input" => "a"}, %{"input" => "b"}])
      evaluator(c, "exact", "exact", %{})

      base = %{
        "env_id" => c.env.id,
        "dataset" => "d",
        "subjects" => [%{"model" => "oai/gpt"}],
        "evaluators" => ["exact"],
        "cost_cap_micros" => 1_000
      }

      for {k, v} <- [
            {"subjects", []},
            {"subjects", [%{"x" => 1}]},
            {"subjects", [%{"prompt" => "missing"}]},
            {"subjects", for(_ <- 1..5, do: %{"model" => "m"})},
            {"evaluators", ["nope"]},
            {"params", %{"stream" => true}},
            {"dataset", "missing"}
          ] do
        assert {:error, %{code: code}} = run(c, "ai_eval_runs.create", Map.put(base, k, v)),
               inspect({k, v})

        assert code in [:invalid_input, :not_found]
      end

      assert {:error, %{code: :unsupported_feature}} =
               run(c, "ai_eval_runs.create", Map.put(base, "subjects", [%{"preset" => "p"}]))

      assert {:ok, r} = run(c, "ai_eval_runs.create", Map.put(base, "max_items", 1))
      assert r.status == "queued" and r.items_total == 1 and r.dataset_id == d.id
      assert [%Oban.Job{args: %{"run_id" => id}, queue: "ai_async"}] = Repo.all(Oban.Job)
      assert id == r.id

      assert {:ok, %{runs: [%{id: ^id}]}} =
               run(c, "ai_eval_runs.list", %{"env_id" => c.env.id, "status" => "queued"})

      assert {:ok, %{runs: []}} =
               run(c, "ai_eval_runs.list", %{"env_id" => c.env.id, "status" => "completed"})

      assert {:ok, %{status: "canceled"}} =
               run(c, "ai_eval_runs.cancel", %{"env_id" => c.env.id, "id" => id})

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_runs.cancel", %{"env_id" => c.env.id, "id" => id})

      # a canceled run does nothing when its job runs
      assert :ok = Runner.run(id)

      assert {:ok, %{status: "canceled", items_done: 0}} =
               run(c, "ai_eval_runs.get", %{"env_id" => c.env.id, "id" => id})
    end

    test "a run whose worker was lost is failed by the sweep; a live one is not", c do
      {:ok, _} = Evals.create_dataset(c.p.id, %{slug: "d"})
      {:ok, _} = Evals.add_items(c.p.id, "d", [%{"input" => "a"}])
      evaluator(c, "exact", "exact", %{})

      base = %{
        "env_id" => c.env.id,
        "dataset" => "d",
        "subjects" => [%{"model" => "oai/gpt"}],
        "evaluators" => ["exact"],
        "cost_cap_micros" => 1_000
      }

      {:ok, lost} = run(c, "ai_eval_runs.create", base)
      {:ok, live} = run(c, "ai_eval_runs.create", Map.put(base, "max_items", 1))
      old = DateTime.add(DateTime.utc_now(), -3_600, :second)

      import Ecto.Query

      Repo.update_all(from(x in Ket.AI.EvalRun, where: x.id == ^lost.id),
        set: [status: :running, updated_at: old]
      )

      Repo.update_all(from(x in Ket.AI.EvalRun, where: x.id == ^live.id), set: [status: :running])

      assert Runner.fail_stale() == 1

      assert {:ok, %{status: "failed", error: "the run's worker was lost"}} =
               run(c, "ai_eval_runs.get", %{"env_id" => c.env.id, "id" => lost.id})

      assert {:ok, %{status: "running"}} =
               run(c, "ai_eval_runs.get", %{"env_id" => c.env.id, "id" => live.id})

      # a running run's job (a rescued duplicate) does not start it again
      assert :ok = Runner.run(live.id)

      assert {:ok, %{status: "running", items_done: 0}} =
               run(c, "ai_eval_runs.get", %{"env_id" => c.env.id, "id" => live.id})
    end

    test "an item with input and a non-list messages is invalid input, not a crash", c do
      {:ok, _} = Evals.create_dataset(c.p.id, %{slug: "d"})

      for bad <- ["text", %{"role" => "user"}] do
        assert {:error, %{code: :invalid_input}} =
                 Evals.add_items(c.p.id, "d", [%{"input" => "a", "messages" => bad}])
      end
    end

    test "online samples are dropped once the ai_online backlog is full", c do
      handler = "evals-dropped-#{System.unique_integer([:positive])}"
      me = self()

      :telemetry.attach(
        handler,
        [:ket, :ai, :eval, :dropped],
        fn _, m, meta, _ -> send(me, {:dropped, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      data = %{env_id: c.env.id, request_id: "r", model: "m", input: "i", output: "o"}

      for chunk <- Enum.chunk_every(1..5_000, 500) do
        Oban.insert_all(Enum.map(chunk, &OnlineEval.new(%{"n" => &1})))
      end

      assert :ok = Evals.enqueue_online(["evo_x"], data)
      assert_received {:dropped, %{count: 1}, %{reason: "backlog"}}

      # only the ai_online queue: in shared sandbox mode other node-global jobs (crons) can land in the table
      assert Oban.Job |> Ecto.Query.where(queue: "ai_online") |> Repo.aggregate(:count) == 5_000
    end

    test "online evals: CRUD, snapshot entries and sampling", c do
      evaluator(c, "exact", "exact", %{})

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_online_evals.create", %{
                 "env_id" => c.env.id,
                 "name" => "o",
                 "evaluators" => ["exact"],
                 "sample_rate" => 0
               })

      {:ok, o} =
        run(c, "ai_online_evals.create", %{
          "env_id" => c.env.id,
          "name" => "o",
          "evaluators" => ["exact"],
          "sample_rate" => 1,
          "models" => ["support"]
        })

      assert [%{id: id, rate: 1.0}] = Snapshot.get(c.env.id).online_evals
      assert id == o.id
      online = Snapshot.get(c.env.id).online_evals
      assert Evals.sample(online, ["support", nil]) == [id]
      assert Evals.sample(online, ["other"]) == []

      {:ok, _} =
        run(c, "ai_online_evals.update", %{
          "env_id" => c.env.id,
          "id" => id,
          "models" => [],
          "sample_rate" => 0.5
        })

      [entry] = Snapshot.get(c.env.id).online_evals
      assert entry.models == nil and entry.rate == 0.5
      hits = Enum.count(1..2_000, fn _ -> Evals.sample([entry], ["x"]) != [] end)
      assert hits > 800 and hits < 1_200

      {:ok, _} =
        run(c, "ai_online_evals.update", %{"env_id" => c.env.id, "id" => id, "enabled" => false})

      assert Snapshot.get(c.env.id).online_evals == []

      assert {:ok, %{online_evals: [%{enabled: false}]}} =
               run(c, "ai_online_evals.list", %{"env_id" => c.env.id})

      assert {:ok, _} = run(c, "ai_online_evals.delete", %{"env_id" => c.env.id, "id" => id})

      assert {:error, %{code: :not_found}} =
               run(c, "ai_online_evals.get", %{"env_id" => c.env.id, "id" => id})
    end

    test "ket.judge is reserved and falls back to ket.decider's targets while unmapped", c do
      {:ok, %{row: p}} =
        Providers.create(
          %{org_id: c.org.id, project_id: c.p.id},
          %{slug: "oai", api_type: :openai, base_url: "https://api.openai.com/v1", api_key: "k"},
          "t"
        )

      {:ok, _} =
        Aliases.set_targets(c.env.id, "ket.decider", %{
          targets: [%{provider_id: p.id, upstream_model: "dec"}]
        })

      assert {:ok, [%{upstream_model: "dec"}]} =
               Snapshot.resolve(Snapshot.get(c.env.id), "ket.judge", :sk)

      {:ok, _} =
        Aliases.set_targets(c.env.id, "ket.judge", %{
          targets: [%{provider_id: p.id, upstream_model: "judge"}]
        })

      assert {:ok, [%{upstream_model: "judge", alias: "ket.judge"}]} =
               Snapshot.resolve(Snapshot.get(c.env.id), "ket.judge", :sk)
    end
  end
end
