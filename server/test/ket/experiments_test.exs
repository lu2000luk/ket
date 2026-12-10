defmodule Ket.ExperimentsTest do
  # Experiments end to end through the Ops (05 §8): metrics, layers and holdouts, the lifecycle (the rule is frozen
  # and bound in the flag payload while running, conclude ships the winner), alerts, the analysis job, and analyses
  # against a fresh ClickHouse database migrated with the real migrations: the sufficient statistics of every
  # metric kind are checked against values computed by hand from the fixture. Oban and the app env are node-global:
  # not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Experiments, Ops, Tenancy}
  alias Ket.Experiments.{Experiment, SQL}
  alias Ket.Experiments.Jobs.Analyze, as: Job
  alias Ket.Flags.{Eval, Hash, Payload, Store}
  alias Ket.Query.Ctx
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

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
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    {:ok, _} =
      Ops.run("flags.create", admin, %{
        "project_id" => prj.id,
        "key" => "f",
        "name" => "F",
        "value_type" => "boolean"
      })

    {:ok, _} =
      Ops.run("flags.update", admin, %{
        "env_id" => env.id,
        "key" => "f",
        "rules" => [%{"expr" => "true", "split" => [["off", 50_000], ["on", 50_000]]}]
      })

    {:ok, _} =
      Ops.run("flags.toggle", admin, %{"env_id" => env.id, "key" => "f", "enabled" => true})

    %{fx: fx, prj: prj, env: env.id, envu: uuid(env.id, "env"), admin: admin}
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  defp op!(c, name, params) do
    case Ops.run(name, c.admin, params) do
      {:ok, out} -> out
      other -> flunk("#{name}: #{inspect(other)}")
    end
  end

  defp metric!(c, key, kind, definition, extra \\ %{}),
    do:
      op!(
        c,
        "metrics.create",
        Map.merge(
          %{project_id: c.prj.id, key: key, name: key, kind: kind, definition: definition},
          extra
        )
      )

  defp experiment!(c, extra \\ %{}) do
    metric!(c, "purchase", "conversion", %{event: "purchase"})

    op!(
      c,
      "experiments.create",
      Map.merge(
        %{
          env_id: c.env,
          key: "exp",
          name: "Exp",
          flag: "f",
          rule_id: "r1",
          primary_metric: "purchase"
        },
        extra
      )
    )
  end

  defp payload_flag(c) do
    %{payload: p} = c.env |> Store.list_for_payload() |> Payload.build(server: true)
    Enum.find(p["flags"], &(&1["key"] == "f"))
  end

  describe "metrics" do
    test "create, get, list, update, delete; definitions are checked and normalized", c do
      m = metric!(c, "rev", "mean", %{event: "purchase", agg: "sum", property: "revenue"})

      assert %{kind: :mean, definition: %{"agg" => "sum", "window_hours" => 168, "filters" => []}} =
               m

      assert %{id: id} = op!(c, "metrics.get", %{project_id: c.prj.id, id: "rev"})

      assert %{metrics: [%{key: "rev"}], next: nil} =
               op!(c, "metrics.list", %{project_id: c.prj.id})

      assert %{direction: :decrease} =
               op!(c, "metrics.update", %{project_id: c.prj.id, id: id, direction: "decrease"})

      # the audit records every changed field, not only definition and name
      assert %{"direction" => _} =
               Repo.one(
                 from a in Ket.Audit.Entry, where: a.op == "metrics.update", select: a.changes
               )

      for bad <- [
            %{kind: "mean", definition: %{event: "x", agg: "sum"}},
            %{kind: "ratio", definition: %{numerator: %{event: "a"}}},
            %{kind: "funnel", definition: %{steps: [%{event: "a"}]}},
            %{kind: "quantile", definition: %{event: "a", property: "p", quantile: 1.5}},
            %{
              kind: "conversion",
              definition: %{event: "a", filters: [%{scope: "event", op: "eq"}]}
            },
            %{kind: "conversion", definition: %{event: "a", window_hours: 0}}
          ] do
        assert {:error, %{code: :invalid_input}} =
                 Ops.run(
                   "metrics.create",
                   c.admin,
                   Map.merge(%{project_id: c.prj.id, key: "b", name: "B"}, bad)
                 )
      end

      assert %{definition: %{"filters" => [%{"prop" => "plan", "op" => "eq", "value" => "pro"}]}} =
               metric!(c, "pro", "conversion", %{
                 event: "purchase",
                 filters: [%{scope: "event", prop: "plan", op: "eq", value: "pro"}]
               })

      assert %{key: "rev"} =
               op!(c, "metrics.delete", %{project_id: c.prj.id, id: "rev"})

      assert {:error, %{code: :not_found}} =
               Ops.run("metrics.get", c.admin, %{project_id: c.prj.id, id: "rev"})
    end
  end

  describe "lifecycle" do
    test "start binds and freezes the rule; layers, holdouts, restart, conclude, archive", c do
      layer = op!(c, "layers.create", %{env_id: c.env, key: "checkout", kind: "layer"})

      hold =
        op!(c, "layers.create", %{env_id: c.env, key: "hold", kind: "holdout", holdout_pct: 1000})

      e =
        experiment!(c, %{
          layer: "checkout",
          layer_range: [0, 50_000],
          guardrail_metrics: ["purchase"]
        })

      assert %{status: :draft, control_variant: "off", layer_id: lid} = e
      assert lid == layer.id

      assert e.analysis["engine"] == "frequentist" and e.analysis["sequential"] and
               e.analysis["cuped"]

      # ranges in a layer are disjoint
      assert {:error, %{code: :conflict}} =
               Ops.run("experiments.create", c.admin, %{
                 env_id: c.env,
                 key: "exp2",
                 name: "E2",
                 flag: "f",
                 rule_id: "r1",
                 primary_metric: "purchase",
                 layer: "checkout",
                 layer_range: [40_000, 60_000]
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("experiments.create", c.admin, %{
                 env_id: c.env,
                 key: "exp3",
                 name: "E3",
                 flag: "f",
                 rule_id: "nope",
                 primary_metric: "purchase"
               })

      assert payload_flag(c)["exp"] == nil

      assert %{status: :running, frozen: frozen, gate: gate} =
               op!(c, "experiments.start", %{env_id: c.env, id: "exp"})

      assert frozen["split"] == [["off", 50_000], ["on", 50_000]]

      assert gate == [
               "and",
               ["layer", layer.salt, 0, 50_000],
               ["not", ["layer", hold.salt, 0, 1000]]
             ]

      f = payload_flag(c)
      assert f["exp"] == %{"id" => e.id, "rule" => "r1"}
      assert [%{"id" => "r1", "if" => ["and", ^gate, _]}] = f["rules"]

      # units in the layer range and out of the holdout are in the experiment; the others fall through to default
      p = Payload.build(Store.list_for_payload(c.env), server: true).payload
      units = for i <- 1..400, do: "u#{i}"
      bucket = &Hash.bucket(&1, "l", &2)

      inside =
        Enum.find(units, &(bucket.(layer.salt, &1) < 50_000 and bucket.(hold.salt, &1) >= 1000))

      outside = Enum.find(units, &(bucket.(layer.salt, &1) >= 50_000))

      held =
        Enum.find(units, &(bucket.(layer.salt, &1) < 50_000 and bucket.(hold.salt, &1) < 1000))

      ctx = &%{"user" => %{"appId" => &1}}

      assert %{experiment_id: exp_id, rule_id: "r1"} =
               Eval.evaluate(p, "f", ctx.(inside))

      assert exp_id == e.id

      assert %{experiment_id: nil, variant: "off"} =
               Eval.evaluate(p, "f", ctx.(outside))

      if held, do: assert(%{experiment_id: nil} = Eval.evaluate(p, "f", ctx.(held)))

      # the frozen rule cannot change, the rest of the flag can
      assert {:error, %{code: :conflict}} =
               Ops.run("flags.update", c.admin, %{
                 "env_id" => c.env,
                 "key" => "f",
                 "rules" => [
                   %{"id" => "r1", "expr" => "true", "split" => [["off", 10_000], ["on", 90_000]]}
                 ]
               })

      assert {:ok, _} =
               Ops.run("flags.update", c.admin, %{
                 "env_id" => c.env,
                 "key" => "f",
                 "targets" => %{"on" => ["u1"]}
               })

      # bucket_by re-randomizes every unit: frozen too
      assert {:error, %{code: :conflict}} =
               Ops.run("flags.update", c.admin, %{
                 "env_id" => c.env,
                 "key" => "f",
                 "bucket_by" => "anonymous"
               })

      # a running experiment only takes some edits
      assert {:error, %{code: :conflict}} =
               Ops.run("experiments.update", c.admin, %{env_id: c.env, id: "exp", rule_id: "r1"})

      assert %{name: "Renamed", analysis: %{"engine" => "bayesian", "alpha" => 0.05}} =
               op!(c, "experiments.update", %{
                 env_id: c.env,
                 id: "exp",
                 name: "Renamed",
                 analysis: %{engine: "bayesian"}
               })

      # holdout changes re-gate the running experiment
      op!(c, "layers.update", %{env_id: c.env, id: "hold", holdout_pct: 2000})

      assert %{gate: ["and", _, ["not", ["layer", _, 0, 2000]]]} =
               op!(c, "experiments.get", %{env_id: c.env, id: "exp"})

      # one running experiment per flag
      op!(c, "experiments.create", %{
        env_id: c.env,
        key: "other",
        name: "O",
        flag: "f",
        rule_id: "r1",
        primary_metric: "purchase"
      })

      assert {:error, %{code: :conflict}} =
               Ops.run("experiments.start", c.admin, %{env_id: c.env, id: "other"})

      # the partial unique index holds even past the check (a concurrent start)
      {:ok, other} = Experiments.get(c.env, "other")

      assert_raise Ecto.ConstraintError, fn ->
        Repo.transaction(fn ->
          other |> Ecto.Changeset.change(status: :running) |> Repo.update!()
        end)
      end

      # metrics and layers in use stay
      assert {:error, %{code: :conflict}} =
               Ops.run("metrics.delete", c.admin, %{project_id: c.prj.id, id: "purchase"})

      assert {:error, %{code: :conflict}} =
               Ops.run("layers.delete", c.admin, %{env_id: c.env, id: "checkout"})

      assert %{status: :stopped, stopped_at: %DateTime{}} =
               op!(c, "experiments.stop", %{env_id: c.env, id: "exp"})

      # stopping untags exposures but keeps the gate: the split must not reach more units than while running
      assert %{"exp" => nil, "rules" => [%{"id" => "r1", "if" => ["and", ["and" | _], _]}]} =
               payload_flag(c)

      # stopped: the rule can change, restart re-freezes it
      assert {:ok, _} =
               Ops.run("flags.update", c.admin, %{
                 "env_id" => c.env,
                 "key" => "f",
                 "rules" => [
                   %{"id" => "r1", "expr" => "true", "split" => [["off", 40_000], ["on", 60_000]]}
                 ]
               })

      assert %{status: :running, frozen: %{"split" => [["off", 40_000], ["on", 60_000]]}} =
               op!(c, "experiments.restart", %{env_id: c.env, id: "exp"})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("experiments.conclude", c.admin, %{
                 env_id: c.env,
                 id: "exp",
                 variant: "nope"
               })

      assert %{experiment: %{status: :concluded, decision: %{"ship" => "on"}}, flag: flag} =
               op!(c, "experiments.conclude", %{
                 env_id: c.env,
                 id: "exp",
                 variant: "on",
                 comment: "ship it"
               })

      assert [%{"id" => "r1", "serve" => "on"} = r] = flag.rules
      refute Map.has_key?(r, "split")
      assert %{"exp" => nil, "rules" => [pr]} = payload_flag(c)
      refute match?(["and", ["and" | _], _], pr["if"])

      assert {:error, %{code: :conflict}} =
               Ops.run("experiments.update", c.admin, %{env_id: c.env, id: "exp", name: "x"})

      assert %{status: :archived} = op!(c, "experiments.archive", %{env_id: c.env, id: "exp"})

      assert %{experiments: [%{key: "exp"}]} =
               op!(c, "experiments.list", %{env_id: c.env, status: "archived"})

      assert %{layers: [_, _]} = op!(c, "layers.list", %{env_id: c.env})

      assert %{layers: [%{key: "hold"}]} =
               op!(c, "layers.list", %{env_id: c.env, kind: "holdout"})
    end

    test "experiments need a user-bucketed flag", c do
      {:ok, _} =
        Ops.run("flags.update", c.admin, %{
          "env_id" => c.env,
          "key" => "f",
          "bucket_by" => "attr:group.company.id"
        })

      metric!(c, "purchase", "conversion", %{event: "purchase"})

      assert {:error, %{code: :invalid_input, message: msg}} =
               Ops.run("experiments.create", c.admin, %{
                 env_id: c.env,
                 key: "exp",
                 name: "Exp",
                 flag: "f",
                 rule_id: "r1",
                 primary_metric: "purchase"
               })

      assert msg =~ "bucketed by user"
    end

    test "a rule that does not split says which, with a fix reason", c do
      {:ok, _} =
        Ops.run("flags.update", c.admin, %{
          "env_id" => c.env,
          "key" => "f",
          "rules" => [
            %{"id" => "r1", "expr" => "true", "split" => [["off", 50_000], ["on", 50_000]]},
            %{"id" => "r2", "expr" => "true", "serve" => "on"}
          ]
        })

      metric!(c, "purchase", "conversion", %{event: "purchase"})
      input = %{env_id: c.env, key: "exp", name: "Exp", flag: "f", primary_metric: "purchase"}

      assert {:error, %{message: "Rule 2 must split" <> _, details: details}} =
               Ops.run("experiments.create", c.admin, Map.put(input, :rule_id, "r2"))

      assert details == %{reason: "rule_not_split", flag: "f", rule_id: "r2", rule_number: 2}

      assert {:error, %{details: %{reason: "rule_missing", rule_id: "r9"}}} =
               Ops.run("experiments.create", c.admin, Map.put(input, :rule_id, "r9"))
    end

    test "conclude with apply_flag needs flags:write", c do
      experiment!(c)
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})
      mem = Repo.insert!(%Member{email: "an@b.c"})
      Repo.insert!(%Membership{org_id: c.admin.org_id, member_id: mem.id, role: "member"})

      Repo.insert!(%Ket.Tenancy.ProjectGrant{
        project_id: c.prj.id,
        member_id: mem.id,
        role: "analyst"
      })

      analyst = %Actor{kind: :member, id: mem.id, org_id: c.admin.org_id}
      args = %{env_id: c.env, id: "exp", variant: "on"}

      assert {:error, %{code: :forbidden}} = Ops.run("experiments.conclude", analyst, args)

      assert {:ok, %{experiment: %{status: :concluded}, flag: nil}} =
               Ops.run("experiments.conclude", analyst, Map.put(args, :apply_flag, false))
    end

    test "conclude shipping to a flag in a protected env waits for a second member", c do
      experiment!(c)
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})

      op!(c, "environments.protection_update", %{env_id: c.env, require_approval: ["flags:write"]})

      args = %{env_id: c.env, id: "exp", variant: "on"}

      assert {:error, %{code: :approval_required, details: %{approval_request: r}}} =
               Ops.run("experiments.conclude", c.admin, args)

      assert %{op: "experiments.conclude", permission: "flags:write"} = r
      assert {:ok, %{status: :running}} = Experiments.get(c.env, "exp")

      mem = Repo.insert!(%Member{email: "b2@b.c"})
      Repo.insert!(%Membership{org_id: c.admin.org_id, member_id: mem.id, role: "admin"})
      b = %Actor{kind: :member, id: mem.id, org_id: c.admin.org_id}

      assert {:ok, %{status: :applied}} =
               Ops.run("approval_requests.approve", b, %{env_id: c.env, id: r.id})

      assert {:ok, %{status: :concluded}} = Experiments.get(c.env, "exp")
      {:ok, f} = Store.get(c.env, "f")
      assert [%{"serve" => "on"}] = f.rules
    end

    test "an analysis computed before a conclude does not revert it to stopped", c do
      experiment!(c, %{stop_on_guardrail: true})
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})
      {:ok, stale} = Experiments.get(c.env, "exp")
      {:ok, _, nil} = Experiments.conclude(c.env, "exp", "on", c.admin, apply_flag: false)

      res = %{
        srm: %{p: 0.5, ok: true, units: %{}},
        guardrails: %{breached: [%{metric: "m", variant: "on"}]}
      }

      now = DateTime.utc_now()

      # the stale result is discarded (a conflict), the breach does not stop the concluded experiment
      assert {:error, %{code: :conflict}} =
               Repo.transact_write(fn ->
                 Experiments.save(%{experiment: stale, result: res, window_end: now, now: now})
               end)

      assert {:ok, %{status: :concluded}} = Experiments.get(c.env, "exp")
    end

    test "alerts: a breached guardrail stops an opted-in experiment and fires webhooks", c do
      experiment!(c, %{stop_on_guardrail: true})
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})
      {:ok, e} = Experiments.get(c.env, "exp")

      res = %{
        srm: %{p: 0.0001, ok: false, units: %{}},
        guardrails: %{breached: [%{metric: "m", variant: "on"}]}
      }

      now = DateTime.utc_now()

      assert {:ok, _} =
               Repo.transact_write(fn ->
                 Experiments.save(%{experiment: e, result: res, window_end: now, now: now})
               end)

      assert {:ok, %{status: :stopped, stop_reason: "guardrail", analyzed_at: %DateTime{}}} =
               Experiments.get(c.env, "exp")

      # starting and stopping also change the flag: flag.changed (22 §19)
      types = fn ->
        Repo.all(from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)
        |> Enum.map(& &1["type"])
        |> Enum.reject(&(&1 == "flag.changed"))
        |> Enum.sort()
      end

      assert types.() == [
               "experiment.guardrail_breached",
               "experiment.srm_mismatch",
               "experiment.started",
               "experiment.stopped"
             ]

      # the same breach and SRM failure in the next analysis of the window do not alert again
      {:ok, e} = Experiments.get(c.env, "exp")
      later = DateTime.add(now, 1)

      assert {:ok, _} =
               Repo.transact_write(fn ->
                 Experiments.save(%{experiment: e, result: res, window_end: later, now: later})
               end)

      assert length(types.()) == 4
    end

    test "a stale analysis is discarded; the stop banner leads; the readout ignores pre-restart results",
         c do
      experiment!(c, %{stop_on_guardrail: true})
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})
      {:ok, e} = Experiments.get(c.env, "exp")
      breach = %{metric: "m", variant: "on"}

      res = %{
        srm: %{p: 0.5, ok: true, units: %{}},
        guardrails: %{breached: [breach]},
        banners: [
          %{level: "error", code: "guardrail_breached"},
          %{level: "info", code: "low_sample"}
        ]
      }

      save = fn e, at ->
        Repo.transact_write(fn ->
          Experiments.save(%{experiment: e, result: res, window_end: at, now: at})
        end)
      end

      # stopped by hand while the analysis ran: the breach must not rewrite the stop or alert
      op!(c, "experiments.stop", %{env_id: c.env, id: "exp"})
      now = DateTime.utc_now()
      assert {:error, %{code: :conflict}} = save.(e, now)
      assert {:ok, %{status: :stopped, stop_reason: "manual"}} = Experiments.get(c.env, "exp")
      assert Repo.aggregate(Experiments.Result, :count) == 0

      # restarted: an analysis of the old window is stale too
      op!(c, "experiments.restart", %{env_id: c.env, id: "exp"})
      assert {:error, %{code: :conflict}} = save.(e, now)

      # a current one stops it, with the stop banner right after the other errors
      {:ok, e} = Experiments.get(c.env, "exp")
      assert {:ok, r} = save.(e, DateTime.utc_now())

      assert Enum.map(r.result.banners, & &1.code) ==
               ["guardrail_breached", "stopped_on_guardrail", "low_sample"]

      assert {:ok, %{status: :stopped, stop_reason: "guardrail"}} = Experiments.get(c.env, "exp")
      assert {:ok, %{verdict: "guardrail_breached"}} = Experiments.readout(c.env, "exp")

      # after a restart that result describes another window
      op!(c, "experiments.restart", %{env_id: c.env, id: "exp"})
      assert {:ok, %{verdict: "no_data"}} = Experiments.readout(c.env, "exp")
    end
  end

  describe "analysis" do
    @day 86_400

    # first exposures 1 h after start; users 1-4 "off", 5-8 "on", 9 saw both (excluded), 10 had no resolved id
    defp seed(c, start) do
      e = uuid(c.exp.id, "exp")
      flag = uuid(c.exp.flag_id, "flg")

      at = fn s ->
        start
        |> DateTime.add(s)
        |> Calendar.strftime("%Y-%m-%d %H:%M:%S.%f")
        |> String.slice(0, 23)
      end

      exposures =
        for(
          {u, v} <- [
            {1, "off"},
            {2, "off"},
            {3, "off"},
            {4, "off"},
            {5, "on"},
            {6, "on"},
            {7, "on"},
            {8, "on"},
            {9, "on"},
            {9, "off"},
            {0, "on"}
          ],
          do: {F.uuid(u), v, at.(3600 + u)}
        )

      values =
        Enum.map_join(exposures, ", ", fn {u, v, ts} ->
          "(toUUID('#{c.envu}'), 'f', toDate('#{String.slice(ts, 0, 10)}'), toUUID('#{u}'), '#{v}', toUUID('#{flag}'), " <>
            "toUUID('#{e}'), toDateTime64('#{ts}', 3, 'UTC'), toDateTime64('#{ts}', 3, 'UTC'), 1, 'd', 'r1', 1, " <>
            "toUUID('00000000-0000-0000-0000-000000000000'), 365)"
        end)

      F.exec!(c.fx, """
      INSERT INTO #{c.fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id, first_ts,
        last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days) VALUES #{values}
      """)

      h = fn hours -> at.(3600 + round(hours * 3600)) end

      F.events(c.fx, [
        # off: u1 views twice then buys 10; u2 bought before exposure (CUPED pre-period); u3 views once
        {"e1", 1, "view", h.(1), env: c.envu},
        {"e2", 1, "view", h.(2), env: c.envu},
        {"e3", 1, "purchase", h.(3), env: c.envu, props: %{"revenue" => 10, "plan" => "free"}},
        {"e4", 2, "purchase", h.(-48), env: c.envu, props: %{"revenue" => 99}},
        {"e5", 3, "view", h.(1), env: c.envu},
        # on: u5 buys 20 then views; u6 views twice, buys 30 (pro) and 5; u7 views; u8 buys after the window
        {"e6", 5, "purchase", h.(1), env: c.envu, props: %{"revenue" => 20}},
        {"e7", 5, "view", h.(2), env: c.envu},
        {"e8", 6, "view", h.(1), env: c.envu},
        {"e9", 6, "view", h.(1.5), env: c.envu},
        {"e10", 6, "purchase", h.(2), env: c.envu, props: %{"revenue" => 30, "plan" => "pro"}},
        {"e11", 6, "purchase", h.(5), env: c.envu, props: %{"revenue" => 5, "plan" => "free"}},
        {"e12", 7, "view", h.(1), env: c.envu},
        {"e13", 8, "purchase", h.(30), env: c.envu, props: %{"revenue" => 1000}},
        # bots and other environments never count
        {"e14", 7, "purchase", h.(1), env: c.envu, bot: 1, props: %{"revenue" => 7}},
        {"e15", 7, "purchase", h.(1), env: F.other_env(), props: %{"revenue" => 7}}
      ])
    end

    setup c do
      exp = experiment!(c)
      op!(c, "experiments.start", %{env_id: c.env, id: "exp"})
      start = DateTime.utc_now() |> DateTime.add(-3 * @day) |> DateTime.truncate(:millisecond)
      Repo.update_all(from(x in Experiment, where: x.id == ^exp.id), set: [started_at: start])
      c = Map.merge(c, %{exp: exp, start: start})
      seed(c, start)
      %{exp: exp, start: start}
    end

    defp ctx(c) do
      {:ok, q} = Ctx.new(env_id: c.env, database: c.fx.db, canon_fn: c.fx.canon)
      %{q: q, conn: c.fx.w}
    end

    defp window(c),
      do: %{
        flag_key: "f",
        experiment: uuid(c.exp.id, "exp"),
        start: c.start,
        end: DateTime.utc_now(),
        cuped_days: 14,
        window_hours: nil
      }

    defp stats!(c, key, kind, definition, extra \\ %{}) do
      m = metric!(c, key, kind, definition, extra)
      {:ok, m} = Experiments.get_metric(c.prj.id, m.id)
      {:ok, rows} = SQL.metric(ctx(c), window(c), m, %{}, true)
      Map.new(rows, &{&1.variant, &1})
    end

    test "exposures: units per variant, multi-exposed and unresolved units excluded", c do
      assert {:ok, {%{"off" => 4, "on" => 4}, 1}} = SQL.exposures(ctx(c), window(c))
    end

    test "conversion with the CUPED covariate; window; filters; bots and other envs excluded",
         c do
      r = stats!(c, "buy", "conversion", %{event: "purchase", window_hours: 24})
      assert %{n: 4, sum_y: 1.0, sum_x: 1.0, sum_x2: 1.0, sum_xy: +0.0, x_pos: 1} = r["off"]
      assert %{n: 4, sum_y: 2.0, sum_x: +0.0} = r["on"]

      # a 168 h window reaches u8's purchase at +30 h
      assert %{"on" => %{sum_y: 3.0}} = stats!(c, "buy7", "conversion", %{event: "purchase"})

      pro =
        stats!(c, "pro", "conversion", %{
          event: "purchase",
          filters: [%{scope: "event", prop: "plan", op: "eq", value: "pro"}]
        })

      assert pro["off"].sum_y == 0.0 and pro["on"].sum_y == 1.0
    end

    test "mean: count, sum, winsorized sum, per-unit average", c do
      assert %{"off" => %{sum_y: 3.0, sum_y2: 5.0}, "on" => %{sum_y: 4.0, sum_y2: 6.0}} =
               stats!(c, "views", "mean", %{event: "view", agg: "count", window_hours: 24})

      rev =
        stats!(c, "rev", "mean", %{
          event: "purchase",
          agg: "sum",
          property: "revenue",
          window_hours: 24
        })

      assert %{sum_y: 10.0, sum_y2: 100.0, sum_x: 99.0} = rev["off"]
      assert %{sum_y: 55.0, sum_y2: 1625.0} = rev["on"]

      # pooled per-unit [0, 0, 0, 0, 0, 10, 20, 35]: the 0.75 quantile (20) caps u6's 35
      w =
        stats!(
          c,
          "revw",
          "mean",
          %{event: "purchase", agg: "sum", property: "revenue", window_hours: 24},
          %{winsorize_pct: 0.75}
        )

      assert w["on"].sum_y == 40.0 and w["off"].sum_y == 10.0

      # avg revenue per purchase: Σrevenue / Σpurchases per arm
      avg =
        stats!(c, "avg", "mean", %{
          event: "purchase",
          agg: "avg",
          property: "revenue",
          window_hours: 24
        })

      assert %{sum_y: 55.0, sum_x: 3.0} = avg["on"]
    end

    test "ratio: revenue per view", c do
      r =
        stats!(c, "rpv", "ratio", %{
          numerator: %{event: "purchase", agg: "sum", property: "revenue"},
          denominator: %{event: "view"},
          window_hours: 24
        })

      assert %{sum_y: 10.0, sum_x: 3.0, sum_xy: 20.0} = r["off"]
      assert %{sum_y: 55.0, sum_x: 4.0, sum_x2: 6.0} = r["on"]
    end

    test "funnel: view then purchase within the window", c do
      r =
        stats!(c, "fun", "funnel", %{
          steps: [%{event: "view"}, %{event: "purchase"}],
          window_hours: 24
        })

      assert r["off"].sum_y == 1.0 and r["on"].sum_y == 1.0
    end

    test "quantile: the interpolated median of per-unit revenue", c do
      r =
        stats!(c, "p50", "quantile", %{
          event: "purchase",
          property: "revenue",
          quantile: 0.5,
          window_hours: 24
        })

      assert %{n: 4, q_n: 4, q: q_off} = r["off"]
      assert %{q: q_on, q_lower: lo, q_upper: hi} = r["on"]
      assert q_off == 0.0 and q_on == 10.0 and lo <= q_on and q_on <= hi
    end

    test "experiments.analyze stores the result; rate limit; results history; the job", c do
      op!(c, "metrics.create", %{
        project_id: c.prj.id,
        key: "rev",
        name: "Revenue",
        kind: "mean",
        definition: %{event: "purchase", agg: "sum", property: "revenue"}
      })

      op!(c, "experiments.update", %{
        env_id: c.env,
        id: "exp",
        secondary_metrics: ["rev"],
        guardrail_metrics: ["rev"]
      })

      r = op!(c, "experiments.analyze", %{env_id: c.env, id: "exp"})
      res = r.result
      assert %{srm: %{ok: true, units: %{"off" => 4, "on" => 4}}, multi_exposed: 1} = res

      assert [
               %{role: "primary", key: "purchase"} = p,
               %{role: "secondary"},
               %{role: "guardrail"} = g
             ] = res.metrics

      assert [%{variant: "off", n: 4, mean: 0.25}, %{variant: "on", n: 4, mean: 0.75} = on] =
               p.variants

      assert is_number(on.p_sequential) and on.outcome in ~w(win loss inconclusive)
      assert %{harm: %{breached: false}} = Enum.at(g.variants, 1)

      assert {:error, %{code: :rate_limited}} =
               Ops.run("experiments.analyze", c.admin, %{env_id: c.env, id: "exp"})

      assert %{results: [%{result: %{"srm" => %{"ok" => true}}}], next: nil} =
               op!(c, "experiments.results", %{env_id: c.env, id: "exp"})

      # the cron queues due experiments, the job analyzes (no rate limit)
      Repo.update_all(from(x in Experiment, where: x.id == ^c.exp.id),
        set: [analyzed_at: DateTime.add(DateTime.utc_now(), -2 * 3600)]
      )

      assert :ok = Experiments.enqueue_due()

      assert [%{"experiment_id" => id}] =
               Repo.all(
                 from j in Oban.Job,
                   where: j.worker == "Ket.Experiments.Jobs.Analyze",
                   select: j.args
               )

      assert id == c.exp.id
      assert :ok = Job.perform(%Oban.Job{args: %{"experiment_id" => id}})

      assert %{results: [_, _]} =
               op!(c, "experiments.results", %{env_id: c.env, id: "exp", limit: 10})
    end

    test "experiments.power from a metric's baseline and from given numbers", c do
      assert %{baseline_units: units, mean: mean, n_per_arm: n} =
               op!(c, "experiments.power", %{
                 env_id: c.env,
                 metric: "purchase",
                 mde: 0.1,
                 days: 30
               })

      # every unit with an event in the last 30 days (u1-u3, u5-u8, the bot's u7 already counted)
      assert units == 7 and mean > 0 and n > 0

      assert %{n_per_arm: n2} =
               op!(c, "experiments.power", %{env_id: c.env, mean: 0.05, sd: 0.218, mde: 0.1})

      assert_in_delta n2,
                      2 * (1.959963984540054 + 0.8416212335729143) ** 2 * 0.218 ** 2 / 0.005 ** 2,
                      1.0e-4

      assert {:error, %{code: :invalid_input}} =
               Ops.run("experiments.power", c.admin, %{env_id: c.env, mde: 0.1})
    end

    test "experiments.compute runs the engine on given statistics", c do
      out =
        op!(c, "experiments.compute", %{
          env_id: c.env,
          control: "off",
          variants: [%{variant: "off", n: 1000}, %{variant: "on", n: 1000}],
          metrics: [
            %{
              metric: "m",
              type: "binomial",
              role: "primary",
              variants: [
                %{variant: "off", n: 1000, sum_y: 50, sum_y2: 50},
                %{variant: "on", n: 1000, sum_y: 80, sum_y2: 80}
              ]
            }
          ],
          analysis: %{"sequential" => false}
        })

      assert %{result: %{metrics: [%{variants: [_, %{lift: lift, p: p}]}]}} = out
      assert_in_delta lift, 0.6, 1.0e-12
      assert p < 0.05

      assert {:error, %{code: :invalid_input}} =
               Ops.run("experiments.compute", c.admin, %{
                 env_id: c.env,
                 control: "x",
                 variants: [],
                 metrics: []
               })

      # a quantile metric missing q or q_nstar is invalid input, not a crash
      assert {:error, %{code: :invalid_input}} =
               Ops.run("experiments.compute", c.admin, %{
                 env_id: c.env,
                 control: "off",
                 variants: [%{variant: "off", n: 10}, %{variant: "on", n: 10}],
                 metrics: [
                   %{
                     metric: "m",
                     type: "quantile_unit",
                     role: "primary",
                     quantile: 0.5,
                     variants: [
                       %{variant: "off", n: 10, q_n: 10},
                       %{variant: "on", n: 10, q_n: 10, q: 1.0}
                     ]
                   }
                 ]
               })
    end
  end
end
