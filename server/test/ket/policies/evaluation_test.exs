defmodule Ket.Policies.EvaluationTest do
  # Policy evaluation and guardrails (05 §8.6.5, #153) against a fresh ClickHouse database migrated with the real
  # migrations: policies.start creates the policy's experiment (arms holdout / explore / policy by its bucket);
  # exposures and purchases generated in ClickHouse for each arm; injected harm in the policy arm (fewer purchases)
  # or an arm ratio mismatch halts the policy and fires policy.halted; the results report policy vs explore vs
  # holdout with the built-in target distance; the experiment lifecycle Ops refuse the policy's experiment; the
  # policies.decide hook overrides a batch before its User Store write. Oban and the app env are node-global.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Behavior, Experiments, Ops, Policies, Tenancy, UserKV}
  alias Ket.Experiments.Experiment
  alias Ket.Flags.Store
  alias Ket.Policies.{Score, Targets}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  defmodule Hooks do
    @moduledoc false
    def handlers(_env, id), do: if(Process.get({:hook, id}), do: [%{script: "t"}], else: [])

    def run_job(_env, id, ctx, opts) do
      case Process.get({:hook, id}) do
        nil -> :none
        fun -> fun.(ctx.(), opts)
      end
    end
  end

  @zero "00000000-0000-0000-0000-000000000000"
  @dims ["evt:buy", "evt:visit"]
  @delta %{
    "banner" => %{"ten" => {[0.6, -0.1], [0.05, 0.04]}, "twenty" => {[1.1, -0.35], [0.15, 0.1]}},
    "onb" => %{"on" => {[0.15, 0.45], [0.05, 0.05]}}
  }

  setup_all do
    fx = F.setup_db()
    cfg = [ch: fx.w, database: fx.db, canon_fn: fx.canon]
    for mod <- [Behavior, Policies, Experiments], do: Application.put_env(:ket, mod, cfg)

    on_exit(fn ->
      for mod <- [Behavior, Policies, Experiments], do: Application.delete_env(:ket, mod)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, _} =
      Ops.run("flags.create", admin, %{
        "project_id" => prj.id,
        "key" => "banner",
        "name" => "banner",
        "value_type" => "string",
        "variants" => [
          %{"key" => "off", "value" => "none"},
          %{"key" => "ten", "value" => "10%"},
          %{"key" => "twenty", "value" => "20%"}
        ]
      })

    {:ok, _} =
      Ops.run("flags.create", admin, %{
        "project_id" => prj.id,
        "key" => "onb",
        "name" => "onb",
        "value_type" => "boolean"
      })

    {:ok, s} =
      Ops.run("behavior_spaces.create", admin, %{
        project_id: prj.id,
        key: "core",
        name: "Core",
        definition: %{
          window_days: 28,
          transform: "log1p",
          features: [%{kind: "event_rate", event: "buy"}, %{kind: "event_rate", event: "visit"}]
        }
      })

    bmodel =
      Repo.insert!(%Behavior.Model{
        space_id: s.id,
        env_id: env.id,
        model_version: 1,
        stats: %{"dim_names" => @dims, "definition" => s.definition},
        users: 40,
        computed_at: DateTime.utc_now()
      })

    Repo.insert!(%Behavior.State{
      space_id: s.id,
      env_id: env.id,
      model_version: 1,
      users: 40,
      incremental_users: 0,
      attempted_at: DateTime.utc_now()
    })

    {:ok, _} =
      Ops.run("metrics.create", admin, %{
        project_id: prj.id,
        key: "purchase",
        name: "Purchase",
        kind: "conversion",
        definition: %{event: "purchase"}
      })

    %{
      fx: Map.take(fx, [:db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      admin: admin,
      space: s.id,
      spaceu: uuid(s.id, "bsp"),
      bmodel: bmodel,
      ctx: %{conn: fx.w, database: fx.db, canon_fn: fx.canon, env_id: uuid(env.id, "env")}
    }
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

  defp create!(c, key) do
    op!(c, "policies.create", %{
      env_id: c.env,
      key: key,
      name: key,
      definition: %{
        space: "core",
        candidates: [
          %{flag: "banner", variants: ["off", "ten", "twenty"]},
          %{flag: "onb", variants: ["off", "on"]}
        ],
        targets: [
          %{key: "buyer", weight: 1, kind: "manual", dims: %{"evt:buy" => 2.0}},
          %{key: "engaged", weight: 0.5, kind: "manual", dims: %{"evt:visit" => 1.0}}
        ],
        dim_weights: %{"evt:buy" => 2.0},
        explore_bp: 2000,
        holdout_bp: 2000,
        use_clusters: false
      }
    })
  end

  defp deltas do
    Map.new(@delta, fn {f, vs} ->
      {f,
       Map.new(vs, fn {v, {delta, se}} ->
         {v,
          %{"exploitable" => true, "delta" => delta, "se" => se, "n" => 2000, "n_control" => 2000}}
       end)}
    end)
  end

  # a ready model made current (as a fit does), the policy active
  defp model!(c, key) do
    {:ok, p} = Policies.get(c.env, key)
    {:ok, targets, seeds} = Targets.compute(p.definition, c.bmodel, c.ctx)

    {scorers, meta} =
      Score.build(p.definition, Policies.controls(p), deltas(), @dims, targets, seeds)

    Repo.insert!(%Policies.Model{
      id: Ket.ID.generate("plm"),
      policy_id: p.id,
      version: 1,
      space_model_version: 1,
      delta_source: :randomized,
      biased: false,
      deltas: deltas(),
      scorers: scorers,
      diagnostics: %{"state" => "ready", "scoring" => meta},
      fitted_at: DateTime.utc_now()
    })

    Repo.update_all(from(x in Policies.Policy, where: x.id == ^p.id),
      set: [current_model: 1, status: :active]
    )

    meta
  end

  defp rule!(c) do
    op!(c, "flags.update", %{
      "env_id" => c.env,
      "key" => "banner",
      "rules" => [%{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}]
    })

    op!(c, "flags.toggle", %{"env_id" => c.env, "key" => "banner", "enabled" => true})
  end

  defp webhooks(type),
    do:
      Repo.all(from j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)
      |> Enum.filter(&(&1["type"] == type))

  @arms %{
    "holdout" => {1_000_000, "r1", "off", "TARGETING_MATCH", "POLICY_HOLDOUT"},
    "explore" => {2_000_000, "r1#explore", "ten", "SPLIT", ""},
    "policy" => {3_000_000, "r1", "ten", "TARGETING_MATCH", "POLICY"}
  }

  defp units(first, n) do
    """
    SELECT toUUID(concat('00000000-0000-0000-0000-',
             leftPad(lower(hex(toUInt64(#{first} + number))), 12, '0'))) AS uid, number
    FROM numbers(#{n})
    """
  end

  # per arm: `n` exposed units since `t0`, `pct` % of them purchase after exposure, each with a vector
  # [number % 5 · 0.5, 0.5] in the space's model 1
  defp seed!(c, t0, arms) do
    flag = Repo.one!(from f in Ket.Flags.Flag, where: f.key == "banner", select: f.id)
    t = t0 |> Calendar.strftime("%Y-%m-%d %H:%M:%S.%f") |> String.slice(0, 23)

    for {arm, {n, pct}} <- arms do
      {first, rule, variant, reason, detail} = @arms[arm]
      us = units(first, n)

      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id,
        first_ts, last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days, reason,
        reason_detail)
      SELECT toUUID('#{c.envu}'), 'banner', toDate(ts), uid, '#{variant}', toUUID('#{uuid(flag, "flg")}'),
        toUUID('#{@zero}'), ts, ts, 1, 'd', '#{rule}', 1, toUUID('#{@zero}'), 365, '#{reason}', '#{detail}'
      FROM (SELECT uid, number, toDateTime64('#{t}', 3, 'UTC') + toIntervalSecond(number % 600) AS ts
            FROM (#{us}))
      """)

      Ch.query!(
        c.fx.w,
        """
        INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, session_id, is_bot,
          retention_days, received_at, properties)
        SELECT toUUID('#{c.envu}'), toDateTime64('#{t}', 3, 'UTC') + toIntervalSecond(number % 600 + 60),
          'purchase', generateUUIDv4(number), 'd', uid, toUUID('#{@zero}'), 0, 365,
          toDateTime64('#{t}', 3, 'UTC'), CAST('{}' AS JSON)
        FROM (#{us}) WHERE number % 100 < #{pct}
        """,
        [],
        settings: [insert_deduplicate: 0]
      )

      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.user_behavior_vectors
        (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
      SELECT toUUID('#{c.envu}'), toUUID('#{c.spaceu}'), 1, today(), uid,
        [toFloat32(number % 5) * 0.5, toFloat32(0.5)], 0, 1
      FROM (#{us})
      """)
    end
  end

  # the policy started, its model current, its rule on banner, the experiment's window opened 2 h ago
  defp running!(c, start \\ %{}) do
    create!(c, "pg")
    out = op!(c, "policies.start", Map.merge(%{env_id: c.env, id: "pg"}, start))
    meta = model!(c, "pg")
    rule!(c)
    from = DateTime.add(DateTime.utc_now(), -7200, :second)

    Repo.update_all(from(e in Experiment, where: e.id == ^out.experiment_id),
      set: [started_at: from]
    )

    {out, meta, DateTime.add(from, 600, :second)}
  end

  test "policies.start creates the experiment; harm in the policy arm halts the policy", c do
    {out, meta, t0} = running!(c, %{primary_metric: "purchase"})
    assert out.status == "learning" and is_binary(out.experiment_id)

    {:ok, e} = Experiments.get(c.env, out.experiment_id)
    {:ok, purchase} = Experiments.get_metric(c.prj.id, "purchase")
    {:ok, dist} = Experiments.get_metric(c.prj.id, "ket-policy-distance")
    {:ok, pol} = Policies.get(c.env, "pg")

    assert %{status: :running, policy_id: pid, control_variant: "holdout", key: "policy-pg"} = e
    assert pid == pol.id
    assert e.frozen["split"] == [["holdout", 20_000], ["explore", 20_000], ["policy", 60_000]]
    assert e.primary_metric_id == purchase.id and e.secondary_metric_ids == [dist.id]
    assert e.guardrail_metric_ids == [purchase.id]
    assert dist.direction == :decrease and dist.definition["builtin"] == "policy_distance"

    # the flag payload binds no rule: exposures carry no experiment id, a regular experiment may still run
    {:ok, f} = Store.get(c.env, "banner")
    assert f.rules |> hd() |> Map.has_key?("policy")

    # the policy's experiment is driven by the policy only
    for name <- [
          "experiments.stop",
          "experiments.conclude",
          "experiments.archive",
          "experiments.analyze"
        ] do
      assert {:error, %{code: :conflict}} =
               Ops.run(
                 name,
                 c.admin,
                 %{env_id: c.env, id: e.id, variant: "policy"} |> Map.take(keys(name))
               )
    end

    # 5 % purchase in the policy arm against 30 % in the holdout and explore arms
    seed!(c, t0, %{"holdout" => {400, 30}, "explore" => {400, 30}, "policy" => {1200, 5}})

    assert {:ok, %{halted: true, policy: p}} = Policies.check(c.env, "pg")

    assert %{status: :halted, halt_reason: %{"reason" => "primary_metric", "breached" => [b]}} = p
    assert b["metric"] == purchase.id

    assert [
             %{
               "object" => %{
                 "key" => "pg",
                 "reason" => "primary_metric",
                 "previous_status" => "active"
               }
             }
           ] =
             webhooks("policy.halted")

    # every user gets the fallback; the results report the three arms
    r = op!(c, "policies.results", %{env_id: c.env, id: "pg"})
    assert r.status == "halted" and r.control == "holdout" and r.badge == nil
    assert Enum.map(r.arms, & &1.share) == [0.2, 0.2, 0.6]
    res = r.result.result
    assert res["srm"]["ok"] == true

    primary = Enum.find(res["metrics"], &(&1["key"] == "purchase" and &1["role"] == "primary"))

    assert [_, %{"variant" => "explore"}, %{"variant" => "policy", "outcome" => "loss"}] =
             primary["variants"]

    distance = Enum.find(res["metrics"], &(&1["key"] == "ket-policy-distance"))
    assert distance["role"] == "secondary" and distance["direction"] == "decrease"

    # $policy_distance: the arm means of the reference distance of the seeded vectors
    %{a: [a0, a1], b: [b0, b1], c: c0} = Score.distance(meta)
    s = fn x, y -> a0 * x * x - 2 * b0 * x + a1 * y * y - 2 * b1 * y + c0 end
    want = Enum.sum(for k <- 0..4, do: s.(k * 0.5, 0.5)) / 5

    for v <- distance["variants"] do
      assert_in_delta v["mean"], want, 1.0e-6
    end

    # policy vs explore
    assert %{"control" => "explore", "metrics" => vm} = res["vs_explore"]
    vp = Enum.find(vm, &(&1["key"] == "purchase" and &1["role"] == "primary"))

    assert [%{"variant" => "explore"}, %{"variant" => "policy", "outcome" => "loss"}] =
             vp["variants"]

    # resume restarts the window: the old harm is not carried over
    assert %{status: "active"} = op!(c, "policies.resume", %{env_id: c.env, id: "pg"})
    {:ok, e2} = Experiments.get(c.env, out.experiment_id)
    assert e2.status == :running and DateTime.compare(e2.started_at, e.started_at) == :gt
  end

  defp keys("experiments.conclude"), do: [:env_id, :id, :variant]
  defp keys(_), do: [:env_id, :id]

  test "an arm ratio mismatch halts the policy (srm); no harm keeps it running", c do
    {_out, _meta, t0} = running!(c)
    seed!(c, t0, %{"holdout" => {400, 30}, "explore" => {400, 30}, "policy" => {1200, 30}})

    assert {:ok, %{halted: false, policy: %{status: :active}}} = Policies.check(c.env, "pg")
    assert webhooks("policy.halted") == []

    # the hourly cron queues a check per learning or active policy with an experiment
    :ok = Policies.enqueue_check_due()

    assert [%{"policy_id" => _}] =
             Repo.all(
               from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Guard", select: j.args
             )

    # 600 more explore units: the arms no longer match their shares
    seed!(c, t0, %{"explore" => {1000, 30}})
    assert {:ok, %{halted: true, policy: p}} = Policies.check(c.env, "pg")
    assert %{"reason" => "srm", "srm" => %{"p" => sp}} = p.halt_reason
    assert sp < 0.001
    assert [%{"object" => %{"reason" => "srm"}}] = webhooks("policy.halted")

    # the guard's halt is audited as the system
    assert [%{changes: %{"status" => "halted", "halt_reason" => %{"reason" => "srm"}}}] =
             system_halts()

    # a manual halt fires it too, as the member
    {:ok, _} = Policies.resume(c.env, "pg")
    assert %{status: "halted"} = op!(c, "policies.halt", %{env_id: c.env, id: "pg", note: "x"})

    assert %{"actor" => %{"kind" => "member"}} =
             Enum.find(webhooks("policy.halted"), &(&1["object"]["reason"] == "manual"))

    # the Op halt is audited by Ket.Ops, not twice as the system
    assert [_] = system_halts()

    # only a learning or active policy is checked
    assert {:error, %{code: :conflict}} = Policies.check(c.env, "pg")
  end

  defp system_halts,
    do:
      Repo.all(
        from a in Ket.Audit.Entry, where: a.op == "policies.halt" and a.actor_kind == "system"
      )

  test "a share change restarts the experiment with the new arms; delete stops it", c do
    {out, _meta, _t0} = running!(c)
    {:ok, e} = Experiments.get(c.env, out.experiment_id)

    op!(c, "policies.update", %{env_id: c.env, id: "pg", preset: "conservative"})
    {:ok, e2} = Experiments.get(c.env, out.experiment_id)
    assert e2.frozen["split"] == [["holdout", 10_000], ["explore", 5_000], ["policy", 85_000]]
    assert DateTime.compare(e2.started_at, e.started_at) == :gt

    # a new primary metric on resume: the old (auto-added) primary drops from the guardrails to a secondary
    {:ok, dist} = Experiments.get_metric(c.prj.id, "ket-policy-distance")
    {:ok, purchase} = Experiments.get_metric(c.prj.id, "purchase")
    assert e2.guardrail_metric_ids == [dist.id]
    {:ok, _} = Policies.pause(c.env, "pg")
    {:ok, _} = Policies.resume(c.env, "pg", %{primary_metric: "purchase"})
    {:ok, e3} = Experiments.get(c.env, out.experiment_id)
    assert e3.primary_metric_id == purchase.id and e3.guardrail_metric_ids == [purchase.id]
    assert e3.secondary_metric_ids == [dist.id]

    op!(c, "policies.delete", %{env_id: c.env, id: "pg"})

    assert {:ok, %{status: :stopped, stop_reason: "policy_deleted", key: old}} =
             Experiments.get(c.env, e.id)

    # the key is freed: a new policy with the same key starts a new experiment
    assert old =~ ~r/^policy-pg-deleted-/
    create!(c, "pg")
    out2 = op!(c, "policies.start", %{env_id: c.env, id: "pg"})
    assert out2.experiment_id != e.id

    assert {:ok, %{key: "policy-pg", status: :running}} =
             Experiments.get(c.env, out2.experiment_id)
  end

  test "policies.decide overrides a batch before its User Store write", c do
    create!(c, "pg")
    model!(c, "pg")

    users =
      for i <- 0..9, {vis, j} <- Enum.with_index([-1.0, 0.25, 1.5, 2.75]) do
        usr = Ket.ID.derive_user(c.env, :app_user, "u#{i}_#{j}")
        {usr, uuid(usr, "usr"), [-2.0 + i * 0.5, vis]}
      end

    values =
      Enum.map_join(users, ", ", fn {_, u, [a, b]} ->
        "(toUUID('#{c.envu}'), toUUID('#{c.spaceu}'), 1, today(), toUUID('#{u}'), [#{a}, #{b}], 0, 1)"
      end)

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_behavior_vectors
      (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
    VALUES #{values}
    """)

    test = self()
    {:ok, m} = Policies.model(c.env, "pg")
    compiled = Score.compile(m.scorers, m.diagnostics["scoring"])

    # the first two changed users: one to the fallback, one to a banner variant the model did not pick; plus an
    # unknown user and an unknown variant
    Process.put({:hook, "policies.decide:pg"}, fn ctx, _opts ->
      send(test, {:batch, ctx})
      [a, b | _] = ctx.batch
      vec = Enum.map(@dims, &b.dims[&1])
      picked = Score.pick(Score.scores(compiled, vec, 0), 1.0).assignment["banner"]
      send(test, {:forced, if(picked == "twenty", do: "ten", else: "twenty")})
      forced = if picked == "twenty", do: "ten", else: "twenty"

      {:ok,
       %{
         results: [
           %{
             a.userId => nil,
             b.userId => %{"banner" => forced},
             "usr_unknown" => nil,
             List.last(ctx.batch).userId => %{"banner" => "blue"}
           }
         ],
         effects: [],
         failures: []
       }}
    end)

    assert {:ok, run} = Policies.assign(c.env, "pg", hooks: Hooks)
    assert_received {:batch, %{policy: %{key: "pg", modelVersion: 1}, batch: batch}}
    assert length(batch) == run.changed and run.changed > 2
    [a, b | _] = batch
    assert %{dims: %{"evt:buy" => _, "evt:visit" => _}, current: nil, scores: [_ | _]} = a
    assert run.decide == %{batches: 1, overridden: 2, invalid: 2, failed: 0}

    kv = fn usr ->
      {:ok, e} = UserKV.get(c.env, usr, "$policy.pg")
      e && e.value
    end

    assert_received {:forced, forced}
    assert %{"a" => fallback, "m" => 1} = kv.(a.userId)
    assert fallback == %{}
    assert %{"a" => %{"banner" => ^forced}} = kv.(b.userId)

    # hysteresis and explain see the overrides: the latest row up to the completed run
    {:ok, %{row: rb}} = Policies.assignment(c.env, "pg", %{user_id: b.userId})
    assert rb.assignment["banner"] == forced
    {:ok, %{row: ra}} = Policies.assignment(c.env, "pg", %{user_id: a.userId})
    assert ra.assignment == %{"banner" => "off", "onb" => "off"}

    # a failing hook fails the run before its last attempt; on the last one the model's choice stands
    Process.put({:hook, "policies.decide:pg"}, fn _, _ ->
      {:error, Ket.Error.new(:hook_failed, "x")}
    end)

    later = System.os_time(:millisecond) + 86_400_000 * 30

    assert {:error, %{code: :hook_failed}} =
             Policies.assign(c.env, "pg", hooks: Hooks, last_attempt: false, now_ms: later)
  end
end
