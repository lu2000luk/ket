defmodule Ket.Messaging.BroadcastRunsTest do
  # Broadcast runs (#418, 22 §3, §5, §7, §8): deterministic assignment within ± 1 % of the weights on 100 000
  # synthetic users, the A/B decision on fixture outcomes (winner, each fallback, a guardrail exclusion, too few
  # delivered), and on every analytics backend a test_then_winner run end to end: the snapshot, the holdout that
  # never receives a send, the test sends per variant, re-run jobs that send nothing twice, the automatic winner and
  # the remainder with the winner's content; pause and resume; a manual pick and a recurring run reusing the
  # winner; the broadcasts.* Ops. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.Messaging.{Audience, AudienceLists, BroadcastRun, Broadcasts, Delivery, Template}
  alias Ket.Messaging.Broadcasts.{Decide, Outcomes, Runs}
  alias Ket.Ops
  alias Ket.QueryFixture, as: F
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  @workers %{
    plan: Ket.Messaging.Jobs.BroadcastRunPlan,
    send: Ket.Messaging.Jobs.BroadcastRunSend,
    chunk: Ket.Messaging.Jobs.BroadcastRunChunk,
    decide: Ket.Messaging.Jobs.BroadcastDecide
  }

  @users 40

  describe "assignment and the decision (pure)" do
    test "assignment is deterministic and within ± 1 % of the weights on 100 000 users" do
      b = %{
        "holdout" => %{"fraction" => 10_000},
        "ab" => %{"mode" => "test_then_winner", "test_fraction" => 30_000},
        "variants" => [
          %{"key" => "a", "weight" => 50_000},
          %{"key" => "b", "weight" => 30_000},
          %{"key" => "c", "weight" => 20_000}
        ]
      }

      users = for i <- 1..100_000, do: "usr_synthetic#{i}"
      got = Enum.map(users, &Runs.assign(b, "jrn_x", "bcr_y", &1))

      assert got == Enum.map(users, &Runs.assign(b, "jrn_x", "bcr_y", &1))

      phases = Enum.frequencies_by(got, &elem(&1, 0))
      near(phases["holdout"] / 100_000, 0.10)
      near(phases["test"] / 100_000, 0.30)
      near(phases["remainder"] / 100_000, 0.60)

      test = for {"test", v} <- got, do: v
      freq = Enum.frequencies(test)
      near(freq["a"] / length(test), 0.5)
      near(freq["b"] / length(test), 0.3)
      near(freq["c"] / length(test), 0.2)
      assert Enum.all?(got, fn {p, v} -> p == "test" or v == "" end)

      split = %{b | "ab" => %{"mode" => "split"}}
      got = Enum.map(users, &Runs.assign(split, "jrn_x", "bcr_y", &1))
      sent = for {"all", v} <- got, do: v
      near(length(sent) / 100_000, 0.90)
      freq = Enum.frequencies(sent)
      near(freq["a"] / length(sent), 0.5)
      near(freq["c"] / length(sent), 0.2)
    end

    test "fixture outcomes: a winner, each fallback, a guardrail exclusion, too few delivered" do
      ab = %{
        "metric" => "click_rate",
        "min_per_variant" => 100,
        "threshold" => 0.95,
        "guardrails" => ["unsubscribe_rate"],
        "fallback" => "best_observed"
      }

      o = fn d, c, u ->
        %{"recipients" => d, "delivered" => d, "clicked" => c, "unsubscribed" => u}
      end

      assert {:winner, "b", "auto", d} =
               Decide.decide(
                 ab,
                 ~w(a b),
                 %{"a" => o.(1000, 50, 0), "b" => o.(1000, 120, 0)},
                 false
               )

      assert d["variants"]["b"]["prob_best"] > 0.99 and d["excluded"] == []

      tie = %{"a" => o.(1000, 100, 0), "b" => o.(1000, 104, 0)}
      assert {:winner, "b", "fallback", _} = Decide.decide(ab, ~w(a b), tie, false)

      assert {:winner, "a", "fallback", _} =
               Decide.decide(%{ab | "fallback" => "control"}, ~w(a b), tie, false)

      assert {:manual, %{"reason" => _}} =
               Decide.decide(%{ab | "fallback" => "manual"}, ~w(a b), tie, false)

      # b clicks more but drives unsubscribes: excluded, so a wins on its own
      breach = %{"a" => o.(1000, 50, 2), "b" => o.(1000, 120, 60)}

      assert {:winner, "a", _, %{"excluded" => ["b"]}} = Decide.decide(ab, ~w(a b), breach, false)

      few = %{"a" => o.(50, 5, 0), "b" => o.(1000, 120, 0)}
      assert {:wait, %{"waiting" => "min_per_variant"}} = Decide.decide(ab, ~w(a b), few, false)
      assert {:winner, _, "fallback", _} = Decide.decide(ab, ~w(a b), few, true)

      revenue = %{
        "a" => %{"recipients" => 500, "delivered" => 500, "revenue" => 500, "revenue_sq" => 1000},
        "b" => %{"recipients" => 500, "delivered" => 500, "revenue" => 1500, "revenue_sq" => 6000}
      }

      assert {:winner, "b", "auto", _} =
               Decide.decide(%{ab | "metric" => "revenue_per_recipient"}, ~w(a b), revenue, false)

      [p1, p2] = Decide.prob_best([{:beta, 51, 951}, {:beta, 51, 951}])
      assert_in_delta p1, 0.5, 0.01
      assert_in_delta p1 + p2, 1.0, 1.0e-9
    end
  end

  defp near(x, want), do: assert_in_delta(x, want, 0.01)

  # --- runs on the analytics backend --------------------------------------------------------------------------------

  setup_all do
    fx = F.setup_db()
    cfg = [ch: fx.w, database: fx.db, canon_fn: fx.canon]
    Application.put_env(:ket, Ket.Cohorts, cfg)
    Application.put_env(:ket, AudienceLists, cfg)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Cohorts)
      Application.delete_env(:ket, AudienceLists)
      F.drop(fx)
    end)

    %{fx: Map.take(fx, [:backend, :db, :canon, :w, :r])}
  end

  setup ctx do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    esp = FakeESP.start()

    previous =
      for k <- [Ket.Messaging, Ket.Messaging.Journeys],
          into: %{},
          do: {k, Application.get_env(:ket, k)}

    Application.put_env(:ket, Ket.Messaging, allow_hosts: ["127.0.0.1"])
    t0 = DateTime.truncate(DateTime.utc_now(), :second)
    clock = start_supervised!({Agent, fn -> t0 end})

    Application.put_env(:ket, Ket.Messaging.Journeys,
      clock: fn -> Agent.get(clock, & &1) end,
      profiles: fn _env, usr ->
        %{
          props: %{
            "$email" => "#{String.slice(usr, -8, 8)}@example.com",
            "$marketing_opt_out" => false
          },
          country: "US"
        }
      end,
      emit: fn _env, _events -> :ok end
    )

    on_exit(fn ->
      FakeESP.stop(esp)

      for {k, v} <- previous,
          do: if(v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k))
    end)

    {:ok, _} =
      Ops.run("channels.connect", c.admin, %{
        env_id: c.env,
        provider: "postmark",
        name: "pm",
        config: %{"from" => "news@example.com", "base_url" => FakeESP.url(esp, "postmark")},
        secrets: %{"api_key" => "k"}
      })

    {:ok, _} =
      Ops.run("messaging_settings.update", c.admin, %{env_id: c.env, postal_address: "1 Main St"})

    {:ok, _} =
      Ops.run("topics.create", c.admin, %{
        project_id: c.project,
        key: "news",
        name: "News",
        channels: ["email"],
        default_status: "opted_in"
      })

    for k <- ~w(news-a news-b) do
      {:ok, _} =
        Ops.run("templates.create", c.admin, %{
          project_id: c.project,
          key: k,
          name: k,
          channel: "email",
          category: "marketing",
          topic: "news",
          content: %{
            "default_locale" => "en",
            "locales" => %{
              "en" => %{
                "subject" => "News #{k}",
                "html" =>
                  ~s(<p>#{k}</p><a href="{{ ket.unsubscribe_url }}">unsubscribe</a> {{ ket.postal_address }})
              }
            }
          }
        })
    end

    c = Map.merge(c, %{fx: ctx.fx, envu: uuid(c.env, "env"), clock: clock})
    seed(c)
    c
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  defp seed(c) do
    day = "#{Date.add(Date.utc_today(), -1)} 10:00:00"
    F.events(c.fx, for(n <- 1..@users, do: {"#{c.env}-#{n}", n, "view", day, env: c.envu}))

    for n <- 1..@users do
      F.exec!(c.fx, """
      INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(n)}'), 'plan', '"pro"', 'string', 1, 0, now64(3), generateUUIDv4()
      """)
    end
  end

  defp block(over) do
    Map.merge(
      %{
        "audience" => %{
          "include" => [%{"filter" => [%{"prop" => "plan", "op" => "eq", "value" => "pro"}]}]
        },
        "channels" => [%{"channel" => "email"}],
        "variants" => [
          %{
            "key" => "a",
            "weight" => 50_000,
            "content" => %{"email" => %{"template" => "news-a"}}
          },
          %{
            "key" => "b",
            "weight" => 50_000,
            "content" => %{"email" => %{"template" => "news-b"}}
          }
        ]
      },
      over
    )
  end

  defp schedule!(c, key, b, attrs \\ %{}) do
    {:ok, _} =
      Ops.run("broadcasts.create", c.admin, %{env_id: c.env, key: key, name: key, broadcast: b})

    {:ok, out} =
      Ops.run("broadcasts.schedule", c.admin, Map.merge(%{env_id: c.env, id: key}, attrs))

    out.broadcast
  end

  # performs the pending jobs of one worker once (any schedule), oldest first; returns their results
  defp step(worker) do
    mod = @workers[worker]
    name = inspect(mod)

    jobs =
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == ^name and j.state in ["available", "scheduled"],
          order_by: j.id
        )
      )

    for j <- jobs do
      Repo.delete!(j)
      mod.perform(j)
    end
  end

  defp run!(jid),
    do:
      Repo.one!(
        from(r in BroadcastRun, where: r.journey_id == ^jid, order_by: [desc: r.run], limit: 1)
      )

  defp deliveries(run_id),
    do: Repo.all(from(d in Delivery, where: d.run_id == ^run_id, order_by: d.id))

  defp recipients(c, key, filters \\ %{}) do
    {:ok, %{recipients: rs}} =
      Ops.run(
        "broadcasts.recipients",
        c.admin,
        Map.merge(%{env_id: c.env, id: key, limit: 200}, filters)
      )

    rs
  end

  defp advance(c, s), do: Agent.update(c.clock, &DateTime.add(&1, s, :second))

  defp tpl(c, key),
    do: Repo.one!(from(t in Template, where: t.project_id == ^c.project and t.key == ^key)).id

  test "test then winner: snapshot, holdout, test sends, no double sends, the winner to the remainder",
       c do
    b =
      block(%{
        "holdout" => %{"fraction" => 20_000},
        "ab" => %{
          "mode" => "test_then_winner",
          "test_fraction" => 50_000,
          "decide_after_ms" => 3_600_000,
          "min_per_variant" => 1
        }
      })

    bc = schedule!(c, "promo", b)
    assert bc.run["state"] == "planning" and is_binary(bc.run["run_id"])

    [:ok] = step(:plan)
    r = run!(bc.id)
    assert r.status == "scheduled" and r.counts["recipients"] == @users
    phases = r.counts["phases"]
    assert phases["holdout"] > 0 and phases["test"] > 0 and phases["remainder"] > 0
    assert Enum.sum(Map.values(phases)) == @users

    all = recipients(c, "promo")
    assert length(all) == @users
    assert Enum.frequencies_by(all, & &1.phase) == phases

    # the test phase: one page, one chunk; the run then waits for its decision
    [:ok] = step(:send)
    assert run!(bc.id).status == "deciding"
    chunks = step(:chunk)
    assert Enum.all?(chunks, &(&1 == :ok))

    sent = deliveries(r.id)
    test_users = for x <- all, x.phase == "test", into: %{}, do: {x.user_id, x.variant}
    assert Map.new(sent, &{&1.user_id, &1.variant}) == test_users
    assert Enum.all?(sent, &(&1.source == "broadcast" and &1.channel == "email"))

    assert Enum.all?(sent, fn d ->
             d.template_id == tpl(c, if(d.variant == "a", do: "news-a", else: "news-b"))
           end)

    # chaos: the page and chunk jobs run again (a node died after doing their work): nothing is sent twice
    assert :ok = Runs.dispatch(%{"run_id" => r.id, "phase" => "test", "epoch" => 0, "seq" => 0})
    assert step(:chunk) == []

    Runs.chunk(%{
      "run_id" => r.id,
      "phase" => "test",
      "epoch" => 0,
      "seq" => 0,
      "users" => Enum.map(test_users, fn {u, v} -> [u, v] end)
    })

    assert length(deliveries(r.id)) == map_size(test_users)

    # fixture outcomes: b's recipients all click, a's are only delivered
    for d <- sent do
      status = if d.variant == "b", do: "clicked", else: "delivered"
      Repo.update_all(from(x in Delivery, where: x.id == ^d.id), set: [status: status])
    end

    advance(c, 2 * 3600)
    [:ok] = step(:decide)
    r = run!(bc.id)
    assert {r.status, r.winner, r.winner_reason} == {"sending", "b", "auto"}
    assert r.decision["variants"]["b"]["prob_best"] >= 0.95

    [:ok] = step(:send)
    assert run!(bc.id).status == "completed"
    [:ok] = step(:chunk)

    sent = deliveries(r.id)
    rest = for x <- all, x.phase == "remainder", do: x.user_id
    remainder = Enum.filter(sent, &(&1.user_id in rest))
    assert length(remainder) == length(rest)
    assert Enum.all?(remainder, &(&1.variant == "b" and &1.template_id == tpl(c, "news-b")))

    # the holdout never receives a send
    holdout = for x <- all, x.phase == "holdout", do: x.user_id
    assert holdout != [] and Enum.all?(sent, &(&1.user_id not in holdout))
    assert length(sent) == @users - length(holdout)
    assert Enum.all?(recipients(c, "promo", %{phase: "holdout"}), &(&1.deliveries == []))
    assert Enum.all?(recipients(c, "promo", %{phase: "remainder"}), &(&1.variant == "b"))

    {:ok, %{runs: [run]}} = Ops.run("broadcasts.runs", c.admin, %{env_id: c.env, id: "promo"})
    assert {run.status, run.winner, run.mode} == {"completed", "b", "test_then_winner"}

    {:ok, got} = Ops.run("broadcasts.get", c.admin, %{env_id: c.env, id: "promo"})
    assert got.run["state"] == "completed" and got.run["winner"] == "b"

    # #420: the run's webhook events, in order, each with the run as broadcasts.runs shows it
    events =
      Repo.all(
        from(x in Oban.Job,
          where: x.worker == "Ket.Webhooks.Dispatch",
          order_by: x.id,
          select: x.args
        )
      )

    assert Enum.map(events, & &1["type"]) ==
             ~w(broadcast.run_planned broadcast.run_started broadcast.winner_selected broadcast.run_completed)

    assert Enum.all?(
             events,
             &(&1["object"]["run"]["id"] == r.id and &1["object"]["key"] == "promo")
           )

    assert Enum.at(events, 2)["object"]["run"]["winner"] == "b"
  end

  test "split: pause before the first page, resume where it stopped; a stale page job does nothing",
       c do
    bc = schedule!(c, "split", block(%{"ab" => %{"mode" => "split"}}))
    [:ok] = step(:plan)

    {:ok, paused} = Ops.run("broadcasts.pause", c.admin, %{env_id: c.env, id: "split"})
    assert {paused.status, paused.paused_from} == {"paused", "scheduled"}

    [:ok] = step(:send)
    assert step(:chunk) == [] and deliveries(paused.id) == []

    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("broadcasts.pause", c.admin, %{env_id: c.env, id: "split"})

    {:ok, resumed} =
      Ops.run("broadcasts.resume", c.admin, %{env_id: c.env, id: "split", run: paused.id})

    assert resumed.status == "scheduled"

    # the epoch-0 page job (queued before the pause) is stale
    assert Runs.dispatch(%{"run_id" => paused.id, "phase" => "all", "epoch" => 0, "seq" => 0}) ==
             :ok

    assert step(:chunk) == []

    [:ok] = step(:send)
    [:ok] = step(:chunk)
    sent = deliveries(paused.id)
    assert length(sent) == @users
    assert Enum.sort(Enum.uniq(Enum.map(sent, & &1.variant))) == ["a", "b"]
    assert run!(bc.id).status == "completed"

    # a chunk of a paused run waits
    Repo.update_all(from(x in BroadcastRun, where: x.id == ^paused.id), set: [status: "paused"])

    assert Runs.chunk(%{"run_id" => paused.id, "phase" => "all", "users" => []}) == {:snooze, 60}
    assert {:ok, %{confirm: :always}} = Ops.fetch("broadcasts.resume")
    assert {:ok, %{confirm: :always}} = Ops.fetch("broadcasts.select_winner")
    assert {:ok, %{confirm: :always}} = Ops.fetch("broadcasts.schedule")
  end

  test "manual fallback: the run waits, a member picks; the next run reuses the winner", c do
    b =
      block(%{
        "ab" => %{
          "mode" => "test_then_winner",
          "test_fraction" => 50_000,
          "decide_after_ms" => 3_600_000,
          "min_per_variant" => 1,
          "threshold" => 0.999,
          "fallback" => "manual",
          "reuse_winner" => true
        }
      })

    bc = schedule!(c, "weekly", b, %{recurrence: "rrule:FREQ=DAILY"})
    [:ok] = step(:plan)
    [:ok] = step(:send)
    step(:chunk)
    r = run!(bc.id)

    for d <- deliveries(r.id),
        do: Repo.update_all(from(x in Delivery, where: x.id == ^d.id), set: [status: "delivered"])

    assert {:error, %Ket.Error{code: :conflict}} =
             Runs.select_winner(%{r | status: "sending"}, "a", "x")

    advance(c, 2 * 3600)
    [:ok] = step(:decide)
    assert run!(bc.id).status == "waiting_for_winner"

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("broadcasts.select_winner", c.admin, %{
               env_id: c.env,
               id: "weekly",
               variant: "zz"
             })

    {:ok, picked} =
      Ops.run("broadcasts.select_winner", c.admin, %{env_id: c.env, id: "weekly", variant: "a"})

    assert {picked.winner, picked.winner_reason, picked.status} == {"a", "manual", "sending"}

    [:ok] = step(:send)
    step(:chunk)
    rest = for x <- recipients(c, "weekly", %{phase: "remainder"}), do: x.user_id
    assert Enum.all?(deliveries(r.id), &(&1.user_id not in rest or &1.variant == "a"))

    # the next occurrence sends the winner to everyone, no test
    advance(c, 86_400)
    assert Broadcasts.tick() == 1
    r2 = run!(bc.id)
    assert {r2.run, r2.winner, r2.winner_reason} == {2, "a", "reused"}

    assert r2.config["ab"]["mode"] == "off" and
             Enum.map(r2.config["variants"], & &1["key"]) == ["a"]
  end

  test "broadcasts.update, duplicate, preview and recipients filters", c do
    {:ok, _} =
      Ops.run("broadcasts.create", c.admin, %{
        env_id: c.env,
        key: "old",
        name: "Old",
        cohort: "nobody",
        template: "news-a"
      })

    {:ok, up} =
      Ops.run("broadcasts.update", c.admin, %{
        env_id: c.env,
        id: "old",
        broadcast: block(%{"ab" => %{"mode" => "split"}}),
        expected_rev: 1
      })

    assert up.draft["nodes"]["send"]["type"] == "send_broadcast" and up.draft_rev == 2
    assert up.draft["broadcast"]["variants"] |> length() == 2

    {:ok, copy} =
      Ops.run("broadcasts.duplicate", c.admin, %{env_id: c.env, id: "old", key: "new"})

    assert {copy.key, copy.name, copy.status} == {"new", "Old (copy)", "draft"}
    assert copy.draft["broadcast"] == up.draft["broadcast"]

    {:ok, p} = Ops.run("broadcasts.preview", c.admin, %{env_id: c.env, id: "new", variant: "b"})

    assert {p.variant, p.channel, p.template, p.subject} ==
             {"b", "email", "news-b", "News news-b"}

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("broadcasts.preview", c.admin, %{env_id: c.env, id: "new", variant: "zz"})

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("broadcasts.runs", c.admin, %{env_id: c.env, id: "missing"})

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("broadcasts.recipients", c.admin, %{env_id: c.env, id: "new"})
  end

  test "throttle: each page holds a minute of sends; a cancel after the last page stops its queued chunks",
       c do
    bc =
      schedule!(
        c,
        "slow",
        block(%{"ab" => %{"mode" => "split"}, "schedule" => %{"throttle_per_min" => 15}})
      )

    [:ok] = step(:plan)
    run = run!(bc.id)

    for _ <- 1..3, do: [:ok] = step(:send)
    assert run!(bc.id).status == "completed"

    chunks =
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == ^inspect(@workers.chunk) and j.state in ["available", "scheduled"]
        )
      )

    assert Enum.map(chunks, &length(&1.args["users"])) |> Enum.sort() == [10, 15, 15]

    {:ok, _} = Ops.run("broadcasts.cancel", c.admin, %{env_id: c.env, id: "slow"})
    assert Enum.all?(step(:chunk), &(&1 == :ok))
    assert deliveries(run.id) == []
  end

  test "goal revenue counts only goal events within each recipient's window", c do
    b =
      block(%{
        "ab" => %{
          "mode" => "test_then_winner",
          "test_fraction" => 50_000,
          "metric" => "revenue_per_recipient"
        },
        "goal" => %{
          "event" => "purchase",
          "within_ms" => 3_600_000,
          "revenue" => "properties.amount"
        }
      })

    bc = schedule!(c, "rev", b)
    [:ok] = step(:plan)
    test = recipients(c, "rev", %{phase: "test"})
    slot = hd(test).slot_at
    at = fn s -> slot |> DateTime.add(s, :second) |> Calendar.strftime("%Y-%m-%d %H:%M:%S") end

    # one purchase of 10 inside the hour after the slot, one of 100 after it (still before test_sent_at + within)
    F.events(
      c.fx,
      for n <- 1..@users, {id, s, amount} <- [{"in", 600, 10}, {"late", 7200, 100}] do
        {"#{c.env}-#{id}-#{n}", n, "purchase", at.(s), env: c.envu, props: %{"amount" => amount}}
      end
    )

    Repo.update_all(from(x in BroadcastRun, where: x.journey_id == ^bc.id),
      set: [test_sent_at: DateTime.add(slot, 86_400, :second)]
    )

    {:ok, out} = Outcomes.fetch(run!(bc.id))

    for {v, n} <- Enum.frequencies_by(test, & &1.variant) do
      assert {out[v]["goals"], out[v]["revenue"]} == {n, 10 * n}
    end
  end

  # --- send time (#419, 22 §7.3) ------------------------------------------------------------------------------------

  defp tz!(c, n, zone) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(n)}'), '$timezone', '"#{zone}"', 'string', 2, 0, now64(3), generateUUIDv4()
    """)
  end

  # `k` $session_start signals of user `n` at the local wall-clock time of `t` in `zone`, 1..k weeks earlier
  defp signals(c, n, t, zone, k) do
    local = t |> DateTime.shift_zone!(zone) |> DateTime.to_naive()

    rows =
      for i <- 1..k do
        utc =
          case DateTime.from_naive(NaiveDateTime.add(local, -7 * i, :day), zone) do
            {:ok, dt} -> dt
            {:ambiguous, dt, _} -> dt
            {:gap, _, dt} -> dt
          end
          |> DateTime.shift_zone!("Etc/UTC")

        ts = utc |> DateTime.to_naive() |> NaiveDateTime.to_string() |> String.slice(0, 19)
        {"sig-#{c.env}-#{n}-#{i}", n, "$session_start", ts, env: c.envu}
      end

    F.events(c.fx, rows)
  end

  defp usr(n), do: Audience.usr(F.uuid(n))

  defp slots(c, key), do: Map.new(recipients(c, key), &{&1.user_id, &1})

  defp same?(a, b), do: DateTime.compare(a, b) == :eq

  # the same local weekday and hour as `t` in `from_zone`, in `zone` (the audience's best hour elsewhere)
  defp same_local(t, from_zone, zone),
    do:
      t
      |> DateTime.shift_zone!(from_zone)
      |> DateTime.to_naive()
      |> DateTime.from_naive!(zone)
      |> DateTime.shift_zone!("Etc/UTC")

  defp hours_after(t, h), do: %{DateTime.add(t, h * 3600, :second) | minute: 0, second: 0}

  test "sto: each user's best hour in their zone, sparse users the audience's best hour", c do
    at = Agent.get(c.clock, & &1)
    t1 = hours_after(at, 5)
    t2 = hours_after(at, 10)
    tz!(c, 1, "Asia/Tokyo")
    tz!(c, 2, "America/New_York")
    tz!(c, 3, "Europe/Rome")
    signals(c, 1, t1, "Asia/Tokyo", 5)
    signals(c, 2, t2, "America/New_York", 4)
    signals(c, 3, t2, "Europe/Rome", 1)

    sched = %{"time" => "sto", "sto" => %{"window_ms" => 86_400_000, "min_signals" => 3}}
    schedule!(c, "sto", block(%{"schedule" => sched}))
    [:ok] = step(:plan)

    s = slots(c, "sto")
    assert map_size(s) == @users
    assert same?(s[usr(1)].slot_at, t1)
    assert same?(s[usr(2)].slot_at, t2)

    # user 3 has 1 signal (< 3): the audience's best hour (user 1's Tokyo hour) in Rome; user 4 has no zone: UTC
    assert same?(s[usr(3)].slot_at, same_local(t1, "Asia/Tokyo", "Europe/Rome"))
    assert same?(s[usr(4)].slot_at, same_local(t1, "Asia/Tokyo", "Etc/UTC"))

    for {_, x} <- s do
      ms = DateTime.diff(x.slot_at, at, :millisecond)
      assert ms >= 0 and ms <= 86_400_000
      assert rem(DateTime.to_unix(x.slot_at), 900) == 0
    end

    # the send waits for each slot: nothing is due at `at`
    [:ok] = step(:send)
    assert step(:chunk) == []
  end

  test "recipient_local: the wall-clock time of at in each recipient's zone", c do
    at = Agent.get(c.clock, & &1)
    tz!(c, 1, "Asia/Tokyo")
    tz!(c, 2, "America/New_York")

    schedule!(c, "local", block(%{"schedule" => %{"time" => "recipient_local"}}))
    [:ok] = step(:plan)
    s = slots(c, "local")
    wall = DateTime.to_time(at)

    for {n, zone} <- [{1, "Asia/Tokyo"}, {2, "America/New_York"}] do
      slot = s[usr(n)].slot_at
      assert Time.compare(slot |> DateTime.shift_zone!(zone) |> DateTime.to_time(), wall) == :eq
      ms = DateTime.diff(slot, at, :millisecond)
      assert ms >= 0 and ms <= 86_400_000
    end

    # no zone: the project's (UTC), so `at` itself
    assert same?(s[usr(4)].slot_at, at)
  end

  test "sto with test_then_winner: the test phase sends at at, the remainder by STO after the decision",
       c do
    at = Agent.get(c.clock, & &1)
    t1 = hours_after(at, 5)
    tz!(c, 1, "Asia/Tokyo")
    signals(c, 1, t1, "Asia/Tokyo", 5)

    b =
      block(%{
        "ab" => %{
          "mode" => "test_then_winner",
          "test_fraction" => 50_000,
          "decide_after_ms" => 3_600_000,
          "min_per_variant" => 1
        },
        "schedule" => %{"time" => "sto"}
      })

    schedule!(c, "stoab", b)
    [:ok] = step(:plan)
    rs = recipients(c, "stoab")
    {test, rest} = Enum.split_with(rs, &(&1.phase == "test"))
    assert test != [] and rest != []
    assert Enum.all?(test, &same?(&1.slot_at, at))

    for x <- rest do
      ms = DateTime.diff(x.slot_at, at, :millisecond)
      assert ms >= 3_600_000 and ms <= 3_600_000 + 86_400_000
    end

    case Enum.find(rs, &(&1.user_id == usr(1))) do
      %{phase: "remainder"} = x -> assert same?(x.slot_at, t1)
      _ -> :ok
    end
  end

  test "recipient_local with test_then_winner: remainder slots fall after the test window and the decision",
       c do
    at = Agent.get(c.clock, & &1)
    tz!(c, 1, "Asia/Tokyo")
    tz!(c, 2, "America/New_York")

    b =
      block(%{
        "ab" => %{
          "mode" => "test_then_winner",
          "test_fraction" => 50_000,
          "decide_after_ms" => 3_600_000,
          "min_per_variant" => 1
        },
        "schedule" => %{"time" => "recipient_local"}
      })

    schedule!(c, "localab", b)
    [:ok] = step(:plan)
    {test, rest} = Enum.split_with(recipients(c, "localab"), &(&1.phase == "test"))
    assert test != [] and rest != []

    for x <- test do
      ms = DateTime.diff(x.slot_at, at, :millisecond)
      assert ms >= 0 and ms <= 86_400_000
    end

    # the last test slot can be `at + 24 h`; the decision comes `decide_after_ms` after it
    for x <- rest do
      ms = DateTime.diff(x.slot_at, at, :millisecond)
      assert ms >= 86_400_000 + 3_600_000 and ms <= 2 * 86_400_000 + 3_600_000
    end
  end

  test "a slot inside quiet hours defers at send", c do
    at = Agent.get(c.clock, & &1)
    hhmm = fn t -> t |> DateTime.to_time() |> Time.to_string() |> String.slice(0, 5) end

    {:ok, _} =
      Ops.run("messaging_settings.update", c.admin, %{
        env_id: c.env,
        quiet_hours: %{
          channels: ["email"],
          from: hhmm.(DateTime.add(at, -3600, :second)),
          to: hhmm.(DateTime.add(at, 7200, :second)),
          fallback_tz: "Etc/UTC"
        }
      })

    bc = schedule!(c, "quiet", block(%{"ab" => %{"mode" => "split"}}))
    [:ok] = step(:plan)
    [:ok] = step(:send)
    assert Enum.all?(step(:chunk), &(&1 == :ok))

    sent = deliveries(run!(bc.id).id)
    assert length(sent) == @users
    assert Enum.all?(sent, &({&1.status, &1.reason} == {"deferred", "quiet_hours"}))
  end

  test "messaging_settings sto: defaults, update and validation", c do
    {:ok, got} = Ops.run("messaging_settings.get", c.admin, %{env_id: c.env})
    assert [%{"event" => "$message_opened", "weight" => 3} | _] = got.sto["events"]

    {:ok, up} =
      Ops.run("messaging_settings.update", c.admin, %{
        env_id: c.env,
        sto: %{events: [%{event: "purchase", weight: 5}]}
      })

    assert up.sto == %{"events" => [%{"event" => "purchase", "weight" => 5}]}

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("messaging_settings.update", c.admin, %{
               env_id: c.env,
               sto: %{events: [%{event: "purchase", weight: 0}]}
             })
  end
end
