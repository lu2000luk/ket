defmodule Ket.Experiments.GuardsTest do
  # 05 §5.2: guarded rollouts against a fresh ClickHouse database migrated with the real migrations. The guarded
  # rule's control group is tagged by the evaluator; a regression (crash rate, a library metric, AI errors, an
  # absolute cap) halts the plan through the experiments stats engine (OD-54). Oban and the app env are
  # node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Experiments, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Experiments.Guards
  alias Ket.Experiments.Jobs.Guards, as: Job
  alias Ket.Flags.{Eval, Hash, Payload, RolloutPlan, Rollouts, Store}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @sys %Actor{kind: :system}
  @zero "00000000-0000-0000-0000-000000000000"
  @day 86_400_000

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Experiments, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Experiments)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    {:ok, flag} = Store.create(p.id, %{key: "f", name: "F", value_type: "boolean"}, @sys)

    {:ok, _} =
      Store.update(
        env.id,
        "f",
        %{
          rules: [
            %{"expr" => ~s(user.props.plan == "pro"), "serve" => "on"},
            %{"expr" => "true", "rollout" => 0, "split" => [["on", 100_000]]}
          ]
        },
        @sys
      )

    {:ok, _} = Store.toggle(env.id, "f", true, @sys)

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    now = DateTime.utc_now()

    %{
      fx: fx,
      p: p,
      env: env.id,
      envu: uuid(env.id, "env"),
      flag: flag,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id},
      now: now
    }
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  @crash %{"metric" => "$crash_rate", "max_relative_increase" => 0.1, "action" => "rollback"}

  # a plan set 2 h ago whose first step (10 %) applied then
  defp plan!(c, guards, rule_id \\ "r2") do
    plan = %{
      "mode" => "steps",
      "steps" => [%{"rollout" => 10_000}, %{"after_ms" => @day, "rollout" => 50_000}]
    }

    {:ok, p} =
      Rollouts.set(
        c.env,
        "f",
        %{rule_id: rule_id, plan: plan, guards: guards},
        c.admin,
        DateTime.add(c.now, -7200)
      )

    p
  end

  defp ts(c, s),
    do:
      c.now |> DateTime.add(s) |> Calendar.strftime("%Y-%m-%d %H:%M:%S.%f") |> String.slice(0, 23)

  defp uid(expr),
    do:
      "toUUID(concat('00000000-0000-0000-0000-', leftPad(lower(hex(toUInt64(#{expr}))), 12, '0')))"

  # `count` units from user number `from`, first exposed 1 h ago through `rule_id`
  defp expose(c, rule_id, variant, from, count) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id,
      first_ts, last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days)
    SELECT toUUID('#{c.envu}'), 'f', toDate(t), #{uid("number + #{from}")}, '#{variant}',
      toUUID('#{uuid(c.flag.id, "flg")}'), toUUID('#{@zero}'), t, t, 1, 'd', '#{rule_id}', 1,
      toUUID('#{@zero}'), 365
    FROM (SELECT number, toDateTime64('#{ts(c, -3600)}', 3, 'UTC') AS t FROM numbers(#{count}))
    """)
  end

  defp crash(c, from, count) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.crash_occurrences (env_id, ts, uuid, user_id, retention_days)
    SELECT toUUID('#{c.envu}'), toDateTime64('#{ts(c, -1800)}', 3, 'UTC'), generateUUIDv4(),
      #{uid("number + #{from}")}, 365
    FROM numbers(#{count})
    """)
  end

  defp event(c, name, from, count) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, is_bot, retention_days,
      received_at)
    SELECT toUUID('#{c.envu}'), toDateTime64('#{ts(c, -1800)}', 3, 'UTC'), '#{name}', generateUUIDv4(),
      'd', #{uid("number + #{from}")}, 0, 365, now64(3)
    FROM numbers(#{count})
    """)
  end

  defp ai(c, from, count, status) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.ai_requests (env_id, ts, uuid, user_id, status, retention_days)
    SELECT toUUID('#{c.envu}'), toDateTime64('#{ts(c, -1800)}', 3, 'UTC'), generateUUIDv4(),
      #{uid("number + #{from}")}, '#{status}', 365
    FROM numbers(#{count})
    """)
  end

  # treatment users 1..2000 (0 is the unresolved id), control users 10000..11999
  defp arms(c) do
    expose(c, "r2", "on", 1, 2000)
    expose(c, "$fallthrough:r2", "off", 10_000, 2000)
  end

  defp rule(c, id) do
    {:ok, f} = Store.get(c.env, "f")
    Enum.find(f.rules, &(&1["id"] == id))
  end

  defp plan(c, rule_id \\ "r2") do
    {:ok, p} = Rollouts.get(c.env, %{key: "f", rule_id: rule_id})
    p
  end

  describe "the control group" do
    test "the guarded rule is marked in the payload and its fall-through tagged by the evaluator",
         c do
      plan!(c, [@crash])
      assert [%{guard: ["r2"]}] = Store.list_for_payload(c.env)

      %{payload: server} = c.env |> Store.list_for_payload() |> Payload.build(server: true)
      %{payload: sdk} = c.env |> Store.list_for_payload() |> Payload.build()
      [f] = server["flags"]
      assert %{"locality" => "server", "rules" => [r1, %{"guard" => true}]} = f
      refute Map.has_key?(r1, "guard")
      # SDKs get a stub: every evaluation of a guarded flag goes through Ket's evaluator
      assert [%{"locality" => "server"} = stub] = sdk["flags"]
      refute Map.has_key?(stub, "rules")

      units = for i <- 1..400, do: "u#{i}"
      in? = &(Hash.bucket(c.flag.salt, "r", &1) < 10_000)
      inside = Enum.find(units, in?)
      outside = Enum.find(units, &(not in?.(&1)))
      ctx = fn u -> %{"user" => %{"appId" => u, "props" => %{"plan" => "free"}}} end

      assert %{reason: "SPLIT", rule_id: "r2"} = Eval.evaluate(server, "f", ctx.(inside))

      assert %{reason: "DEFAULT", rule_id: "$fallthrough:r2", variant: "off"} =
               Eval.evaluate(server, "f", ctx.(outside))

      # a unit matched by an earlier rule is in neither arm
      pro = %{"user" => %{"appId" => outside, "props" => %{"plan" => "pro"}}}
      assert %{rule_id: "r1"} = Eval.evaluate(server, "f", pro)

      # once the plan stops, the flag is local again and nothing is tagged
      {:ok, _} = Rollouts.cancel(c.env, %{key: "f", rule_id: "r2"}, c.admin)
      assert [%{guard: []}] = Store.list_for_payload(c.env)
      %{payload: after_cancel} = c.env |> Store.list_for_payload() |> Payload.build(server: true)
      assert %{reason: "DEFAULT", rule_id: nil} = Eval.evaluate(after_cancel, "f", ctx.(outside))
    end

    test "a guarded default serve tags `$fallthrough:$default`", c do
      {:ok, _} = Store.update(c.env, "f", %{rules: []}, @sys)
      plan!(c, [@crash], "$default")
      %{payload: server} = c.env |> Store.list_for_payload() |> Payload.build(server: true)
      assert %{"default" => %{"guard" => true}} = hd(server["flags"])

      outside =
        Enum.find(1..400, &(Hash.bucket(c.flag.salt, "r", "u#{&1}") >= 10_000))

      assert %{reason: "DEFAULT", rule_id: "$fallthrough:$default"} =
               Eval.evaluate(server, "f", %{"user" => %{"appId" => "u#{outside}"}})
    end
  end

  describe "halting" do
    test "a crash regression rolls the rule back to 0, halts, audits and alerts", c do
      plan!(c, [@crash])
      assert rule(c, "r2")["rollout"] == 10_000
      arms(c)
      # 40 % of treatment crash, 10 % of control
      crash(c, 1, 800)
      crash(c, 10_000, 200)

      assert Guards.check_due(now: c.now) == 1

      assert %{status: :halted, applied_rollout: 0, halt_reason: why, guard_results: [g]} =
               plan(c)

      assert %{"reason" => "guard", "action" => "rollback", "guards" => [evidence]} = why
      assert %{"metric" => "$crash_rate", "breached" => true, "reason" => "relative_increase"} = g
      assert %{"treatment" => %{"n" => 2000}, "control" => %{"n" => 2000}} = g
      assert [%{"test" => "relative_increase", "bound" => bound, "lift" => lift}] = g["checks"]
      assert bound > 0.1
      assert_in_delta lift, 3.0, 1.0e-6
      assert evidence["metric"] == "$crash_rate"
      assert rule(c, "r2")["rollout"] == 0

      assert [%{actor_kind: "system", on_behalf_of: on_behalf}] =
               Repo.all(from e in Entry, where: e.op == "flags.rollout_halted")

      assert on_behalf == c.admin.id

      # the rollback also changes the flag: flag.changed (22 §19)
      assert ["flag.rollout_halted"] =
               Repo.all(
                 from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args
               )
               |> Enum.map(& &1["type"])
               |> Enum.reject(&(&1 == "flag.changed"))

      # a halted plan does not advance and is not checked again; resume is manual
      assert Rollouts.tick(DateTime.add(c.now, 2 * 86_400)) == 0
      assert Guards.check_due(now: DateTime.add(c.now, 3600)) == 0

      # resume compares from the resume on: the evidence that halted it does not halt it again
      resumed = DateTime.add(c.now, 60)

      assert {:ok, %{status: :active, started_at: ^resumed, guards_checked_at: nil}} =
               Rollouts.resume(c.env, %{key: "f", rule_id: "r2"}, c.admin, resumed)

      assert Guards.check_due(now: DateTime.add(c.now, 120)) == 1
      assert %{status: :active} = plan(c)
    end

    test "a step waits for a recent, error-free guard check", c do
      plan!(c, [@crash])
      due = DateTime.add(c.now, 86_400)
      # never checked: the tick leaves it
      assert Rollouts.tick(due) == 0

      :ok = Rollouts.record_guards(plan(c), [%{metric: "$crash_rate", error: "down"}], due)
      assert Rollouts.tick(due) == 0

      # a clean check long ago is stale too
      :ok = Rollouts.record_guards(plan(c), [%{metric: "$crash_rate"}], c.now)
      assert Rollouts.tick(due) == 0

      assert Guards.check_due(now: due) == 1
      assert Rollouts.tick(due) == 1
      assert %{status: :completed} = plan(c)
      assert rule(c, "r2")["rollout"] == 50_000
    end

    test "no regression: the evidence is stored and the plan keeps going", c do
      plan!(c, [@crash])
      arms(c)
      crash(c, 1, 200)
      crash(c, 10_000, 200)

      assert Guards.check_due(now: c.now) == 1
      assert %{status: :active, guards_checked_at: at, guard_results: [g]} = plan(c)
      assert at != nil
      assert %{"breached" => false, "reason" => nil} = g
      # checked in the last 4 minutes: not due; due again later
      assert Guards.check_due(now: DateTime.add(c.now, 60)) == 0
      assert Guards.check_due(now: DateTime.add(c.now, 300)) == 1
      assert rule(c, "r2")["rollout"] == 10_000
    end

    test "a library metric's decrease pauses the plan and keeps its rollout", c do
      {:ok, _} =
        Experiments.create_metric(c.p.id, %{
          key: "purchase",
          name: "Purchase",
          kind: :conversion,
          definition: %{event: "purchase"}
        })

      plan!(c, [
        %{"metric" => "purchase", "max_relative_decrease" => 0.05, "action" => "pause"},
        @crash
      ])

      arms(c)
      # treatment buys at 5 %, control at 20 %; crash rates equal
      event(c, "purchase", 1, 100)
      event(c, "purchase", 10_000, 400)
      crash(c, 1, 100)
      crash(c, 10_000, 100)

      assert {:ok, %{halted: "pause", results: [buy, crashes]}} =
               Guards.check(plan(c), now: c.now)

      assert %{breached: true, reason: "relative_decrease"} = buy
      assert %{breached: false} = crashes
      assert %{status: :halted, halt_reason: %{"action" => "pause"}} = plan(c)
      assert rule(c, "r2")["rollout"] == 10_000
    end

    test "rare events: the absolute cap with min_units; AI error rates", c do
      p =
        plan!(c, [
          %{
            "metric" => "$crash_rate",
            "max_relative_increase" => 0.1,
            "max_absolute" => 0.05,
            "min_units" => 100,
            "action" => "rollback"
          }
        ])

      arms(c)
      # control never crashes: no relative test (zero baseline), the absolute cap decides
      crash(c, 1, 200)

      assert {:ok, %{halted: nil, results: [g]}} = Guards.check(p, now: c.now, halt: false)
      assert %{breached: true, reason: "absolute"} = g
      assert [%{test: "relative_increase", breached: false, error: err}, abs] = g.checks
      assert err != nil
      assert %{test: "absolute", value: value, units: 2000} = abs
      assert_in_delta value, 0.1, 1.0e-9

      # too few units for the cap
      strict = %{p | guards: [Map.put(hd(p.guards), "min_units", 5000)]}

      assert {:ok, %{results: [%{breached: false}]}} =
               Guards.check(strict, now: c.now, halt: false)

      # AI errors: a ratio of errored to all requests per unit
      ai(c, 1, 600, "error")
      ai(c, 601, 1400, "ok")
      ai(c, 10_000, 100, "upstream_aborted")
      ai(c, 10_100, 1900, "ok")

      ai_guard = %{
        "metric" => "$ai_error_rate",
        "max_relative_increase" => 0.2,
        "action" => "pause"
      }

      assert {:ok, %{results: [%{breached: true, treatment: t, control: ctl}]}} =
               Guards.check(%{p | guards: [ai_guard]}, now: c.now, halt: false)

      assert_in_delta t.mean, 0.3, 1.0e-9
      assert_in_delta ctl.mean, 0.05, 1.0e-9
      # report only: nothing stored, nothing halted
      assert %{status: :active, guards_checked_at: nil} = plan(c)
    end
  end

  describe "Ops and checks at set" do
    test "flags.check_rollout_guards runs now; dry_run only reports", c do
      plan!(c, [@crash])
      arms(c)
      crash(c, 1, 800)
      crash(c, 10_000, 200)
      ref = %{"env_id" => c.env, "key" => "f", "rule_id" => "r2"}

      assert {:ok, %{halted: nil, results: [%{breached: true}], plan: %{status: :active}}} =
               Ops.run("flags.check_rollout_guards", c.admin, Map.put(ref, "dry_run", true))

      assert %{status: :active, guards_checked_at: nil} = plan(c)

      assert {:ok, %{halted: "rollback", plan: %{status: :halted}}} =
               Ops.run("flags.check_rollout_guards", c.admin, ref)

      assert {:error, %Error{code: :conflict}} =
               Ops.run("flags.check_rollout_guards", c.admin, ref)

      assert {:ok, %{guard_results: [%{"breached" => true}]}} =
               Ops.run("flags.get_rollout_plan", c.admin, ref)
    end

    test "guard metrics are checked when the plan is set", c do
      set = fn guard ->
        Rollouts.set(
          c.env,
          "f",
          %{
            rule_id: "r2",
            plan: %{"mode" => "steps", "steps" => [%{"rollout" => 1}]},
            guards: [guard]
          },
          c.admin
        )
      end

      path = fn result ->
        assert {:error, %Error{code: :invalid_input, details: %{errors: [e]}}} = result
        e.path
      end

      assert path.(set.(%{@crash | "metric" => "$satisfaction"})) == "guards[0].metric"
      assert path.(set.(%{@crash | "metric" => "$error_event_rate"})) == "guards[0].event"
      assert path.(set.(%{@crash | "metric" => "nope"})) == "guards[0].metric"

      assert path.(set.(%{@crash | "metric" => "met_01h455vb4pex5vsknk084sn02q"})) ==
               "guards[0].metric"

      assert {:ok, _} =
               set.(%{@crash | "metric" => "$error_event_rate"} |> Map.put("event", "$error"))

      assert Repo.aggregate(RolloutPlan, :count) == 1
    end

    test "the job runs every 5 minutes", _c do
      assert Job.cron() == {"*/5 * * * *", Job}
      assert Job.perform(%Oban.Job{}) == :ok
    end
  end
end
