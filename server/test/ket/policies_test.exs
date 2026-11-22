defmodule Ket.PoliciesTest do
  # Behavior policies (05 §8.6) through the Ops, and delta fits (§8.6.3) against a fresh ClickHouse database
  # migrated with the real migrations. Fixture: flag f with randomized units (explore arm, an experiment), a
  # confounded observational group (heavier users get "on" more often and grow more), a rollout split, policy-served
  # and multi-exposed units; flag g with an unbalanced explore arm (SRM). Deltas are checked against a reference
  # computed in Elixir from the same per-unit pre/post vectors. Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Behavior, Ops, Policies, Tenancy}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @tol 1.0e-6
  @exp "00000000-0000-0000-0000-0000000000e9"
  @zero "00000000-0000-0000-0000-000000000000"

  setup_all do
    fx = F.setup_db()
    cfg = [ch: fx.w, database: fx.db, canon_fn: fx.canon]
    Application.put_env(:ket, Behavior, cfg)
    Application.put_env(:ket, Policies, cfg)

    on_exit(fn ->
      Application.delete_env(:ket, Behavior)
      Application.delete_env(:ket, Policies)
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

    for key <- ["f", "g"] do
      {:ok, _} =
        Ops.run("flags.create", admin, %{
          "project_id" => prj.id,
          "key" => key,
          "name" => key,
          "value_type" => "boolean"
        })
    end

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

    # a fresh env id per test: rows of earlier tests in the shared ClickHouse database never match
    c = %{
      fx: Map.take(fx, [:db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      admin: admin,
      space: s.id,
      today: Date.utc_today()
    }

    units = seed(c)
    {:ok, _} = Behavior.compute(env.id, s.id, today: c.today)
    Map.put(c, :units, units)
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  # ---- fixture ----

  defp sigmoid(z), do: 1 / (1 + :math.exp(-z))

  # %{n, flag, group, rows: [{variant, day_offset, reason, rule, experiment?}], a, t}
  defp units do
    :rand.seed(:exsss, {5, 6, 7})

    for {n, flag, group, rows} <- randomized() ++ observed() ++ excluded() ++ srm() do
      %{n: n, flag: flag, group: group, rows: rows, a: rem(n, 5), t: elem(hd(rows), 0) == "on"}
    end
  end

  defp alt(n), do: if(rem(n, 2) == 0, do: "on", else: "off")
  defp one(v, reason, rule, exp?), do: [{v, 0, reason, rule, exp?}]

  defp randomized do
    for(n <- 1..300, do: {n, "f", :explore, one(alt(n), "SPLIT", "r1#explore", false)}) ++
      for n <- 301..400, do: {n, "f", :experiment, one(alt(n), "SPLIT", "r0", true)}
  end

  # heavier users (a = n mod 5) are targeted more often; a rollout split without an experiment is non-random too
  defp observed do
    targeted =
      for n <- 401..1000 do
        on? = :rand.uniform() < sigmoid(-2 + rem(n, 5))

        {n, "f", :observed,
         if(on?,
           do: one("on", "TARGETING_MATCH", "r2", false),
           else: one("off", "DEFAULT", "", false)
         )}
      end

    targeted ++ for n <- 1001..1030, do: {n, "f", :rollout, one(alt(n), "SPLIT", "r3", false)}
  end

  defp excluded do
    for(n <- 1031..1050, do: {n, "f", :served, one(alt(n), "POLICY", "r9", false)}) ++
      for n <- 1051..1060,
          do:
            {n, "f", :multi,
             [{"off", 0, "SPLIT", "r1#explore", false}, {"on", 1, "SPLIT", "r1#explore", false}]}
  end

  defp srm do
    for n <- 2001..2100,
        do:
          {n, "g", :srm, one(if(n <= 2080, do: "on", else: "off"), "SPLIT", "r1#explore", false)}
  end

  # first exposure days spread over 10 days, all with a complete post window
  defp d0(c, n), do: Date.add(c.today, -16 - rem(n, 10))

  # pre: a buys, 2a + 1 visits; post: 2a buys (+ 2 when on), 3 + a visits (− 1 when on)
  defp counts(c, u) do
    d0 = d0(c, u.n)
    t = if u.t and u.group != :multi, do: 1, else: 0

    [
      {"buy", Date.add(d0, -5), u.a},
      {"visit", Date.add(d0, -10), 2 * u.a + 1},
      {"buy", Date.add(d0, 5), 2 * u.a + 2 * t},
      {"visit", Date.add(d0, 8), 3 + u.a - t}
    ]
    |> Enum.filter(fn {_, _, n} -> n > 0 end)
  end

  defp seed(c) do
    us = units()

    exposures =
      for u <- us, {v, off, reason, rule, exp?} <- u.rows do
        day = Date.add(d0(c, u.n), off)
        ts = "#{day} 10:00:00.000"

        "('#{c.envu}', '#{u.flag}', '#{day}', '#{F.uuid(u.n)}', '#{v}', '#{@zero}', " <>
          "'#{if exp?, do: @exp, else: @zero}', '#{ts}', '#{ts}', 1, 'd#{u.n}', '#{rule}', 1, '#{@zero}', 365, " <>
          "'#{reason}', '')"
      end

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, flag_id, experiment_id, first_ts,
      last_ts, exposures, distinct_id, rule_id, flag_version, client_id, retention_days, reason, reason_detail)
    VALUES #{Enum.join(exposures, ", ")}
    """)

    rows =
      for u <- us,
          {event, day, n} <- counts(c, u),
          do: "('#{c.envu}', '#{F.uuid(u.n)}', '#{event}', '#{day}', #{n}, 365)"

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_event_counts (env_id, user_id, event, day, count, retention_days)
    VALUES #{Enum.join(rows, ", ")}
    """)

    us
  end

  # ---- reference ----

  defp lg(v), do: :math.log(1 + v)

  # the unit's pre vector x and post vector y (log1p of per-day rates; the space's mu 0, sigma 1)
  defp vectors(u, t) do
    t = if t, do: 1, else: 0
    {[lg(u.a / 28), lg((2 * u.a + 1) / 28)], [lg((2 * u.a + 2 * t) / 14), lg((3 + u.a - t) / 14)]}
  end

  defp mean(l), do: Enum.sum(l) / length(l)

  defp var(l) do
    m = mean(l)
    Enum.sum(Enum.map(l, &((&1 - m) ** 2))) / (length(l) - 1)
  end

  defp cov(a, b) do
    {ma, mb} = {mean(a), mean(b)}
    Enum.sum(Enum.zip_with(a, b, &((&1 - ma) * (&2 - mb)))) / (length(a) - 1)
  end

  defp cuped_ref(us, k) do
    col = fn t, i -> for u <- us, u.t == t, do: Enum.at(elem(vectors(u, u.t), i), k) end
    {xc, yc, xt, yt} = {col.(false, 0), col.(false, 1), col.(true, 0), col.(true, 1)}
    theta = cov(yc ++ yt, xc ++ xt) / var(xc ++ xt)
    delta = mean(yt) - theta * mean(xt) - (mean(yc) - theta * mean(xc))
    adj = fn x, y -> var(y) + theta * theta * var(x) - 2 * theta * cov(x, y) end
    {delta, :math.sqrt(adj.(xt, yt) / length(xt) + adj.(xc, yc) / length(xc))}
  end

  # IPW DiD with the fitted propensity model; also the true effect over the kept units and the naive difference
  defp ipw_ref(us, w, b, k) do
    scored =
      for u <- us do
        {x, y} = vectors(u, u.t)
        p = sigmoid(Enum.sum(Enum.zip_with(x, w, &(&1 * &2))) + b)
        {u, x, y, p}
      end

    kept = for {_, _, _, p} = s <- scored, p >= 0.05 and p <= 0.95, do: s

    arm = fn t ->
      ws =
        for {u, x, y, p} <- kept,
            u.t == t,
            do: {Enum.at(y, k) - Enum.at(x, k), if(t, do: 1 / p, else: 1 / (1 - p))}

      sw = Enum.sum(Enum.map(ws, &elem(&1, 1)))
      mu = Enum.sum(Enum.map(ws, fn {d, w} -> w * d end)) / sw
      {mu, Enum.sum(Enum.map(ws, fn {d, w} -> w * w * (d - mu) ** 2 end)) / (sw * sw)}
    end

    {m1, v1} = arm.(true)
    {m0, v0} = arm.(false)

    truth =
      mean(
        for {u, _, _, _} <- kept,
            do: Enum.at(elem(vectors(u, true), 1), k) - Enum.at(elem(vectors(u, false), 1), k)
      )

    post = fn t -> for {u, _, y, _} <- scored, u.t == t, do: Enum.at(y, k) end

    {m1 - m0, 1.5 * :math.sqrt(v1 + v0), truth, mean(post.(true)) - mean(post.(false)),
     length(kept)}
  end

  defp close?(a, b, tol \\ @tol), do: abs(a - b) <= tol * max(1.0, abs(b))

  # ---- helpers ----

  defp create!(c, key, flag, extra \\ %{}) do
    definition =
      Map.merge(
        %{
          space: "core",
          candidates: [%{flag: flag, variants: ["off", "on"]}],
          targets: [%{key: "buyer", weight: 1, kind: "manual", dims: %{"evt:buy" => 2}}],
          use_clusters: false
        },
        extra
      )

    {:ok, p} =
      Ops.run("policies.create", c.admin, %{
        env_id: c.env,
        key: key,
        name: key,
        definition: definition
      })

    p
  end

  defp learning!(p) do
    Repo.update_all(from(x in Policies.Policy, where: x.id == ^p.id), set: [status: :learning])
  end

  defp group(c, groups), do: Enum.filter(c.units, &(&1.flag == "f" and &1.group in groups))

  # ---- fits ----

  describe "randomized deltas" do
    test "use only explore-arm and experiment splits; CUPED per dim matches the reference", c do
      p = create!(c, "pf", "f")
      learning!(p)
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today, min_units: 50)

      e = m.deltas["f"]["on"]
      rand = group(c, [:explore, :experiment])

      assert e["n"] == Enum.count(rand, & &1.t) and
               e["n_control"] == Enum.count(rand, &(not &1.t))

      assert e["source"] == "randomized" and e["days"] == 10 and e["exploitable"]

      for k <- 0..1 do
        {delta, se} = cuped_ref(rand, k)
        assert close?(Enum.at(e["raw"], k), delta), "dim #{k}: #{inspect(e)}"
        assert close?(Enum.at(e["se"], k), se)
      end

      # buys go up, visits go down; shrinkage keeps the sign and never grows a delta
      assert Enum.at(e["raw"], 0) > 0 and Enum.at(e["raw"], 1) < 0

      for k <- 0..1,
          do: assert(abs(Enum.at(e["delta"], k)) <= abs(Enum.at(e["raw"], k)) + 1.0e-12)

      d = m.diagnostics
      assert d["state"] == "ready" and m.biased == false and m.delta_source == :randomized
      assert d["controls"] == %{"f" => "off"}
      assert d["srm"]["f"]["ok"] and d["srm"]["f"]["units"] == %{"on" => 150, "off" => 150}

      assert d["excluded"]["f"] == %{
               "multi_exposed" => 10,
               "policy_served" => 20,
               "non_random" => length(group(c, [:observed, :rollout])),
               "unlisted_variant" => 0
             }

      assert d["space"]["dims"] == ["evt:buy", "evt:visit"] and m.space_model_version == 1
      assert {:ok, %{status: :active, current_model: 1}} = Policies.get(c.env, "pf")
    end

    test "each fit computes the targets and the linear scorers (05 §8.6.2)", c do
      # three buyers: their 7 days before a buy make the conditioned target
      day = Date.add(c.today, -3)

      F.events(
        c.fx,
        for(n <- [2, 7, 12], do: {"b#{n}", n, "buy", "#{day} 12:00:00", env: c.envu})
      )

      p =
        create!(c, "pf", "f", %{
          targets: [
            %{key: "buyer", weight: 1, kind: "conditioned", event: "buy"},
            %{key: "m", weight: 0.5, kind: "manual", dims: %{"evt:buy" => 2, "nope" => 1}},
            %{key: "s", weight: 1, kind: "script"}
          ]
        })

      learning!(p)
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today, min_units: 50)
      sc = m.diagnostics["scoring"]

      assert [
               %{"key" => "buyer", "n" => 3, "t" => [_, _], "m" => [1.0, 1.0]},
               %{"key" => "m", "t" => [2.0, +0.0], "m" => [1.0, +0.0], "unknown_dims" => ["nope"]}
             ] = sc["targets"]

      assert sc["skipped"] == [%{"key" => "s", "kind" => "script", "skipped" => "hook_pending"}]
      assert sc["assignments"] == 1 and sc["flags"] == ["f"] and sc["controls"] == %{"f" => "off"}

      assert [%{"key" => "on", "assignment" => %{"f" => "on"}, "cluster" => 0, "beta" => [_, _]}] =
               m.scorers

      # an active policy's new model queues a full assignment run
      assert [%{args: %{"mode" => "full"}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Assign")
    end

    test "below the minimum samples the policy is learning", c do
      p = create!(c, "pf", "f")
      learning!(p)
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today)

      assert m.diagnostics["state"] == "learning"
      refute m.deltas["f"]["on"]["exploitable"]

      assert %{
               "state" => "learning",
               "reasons" => ["min_units"],
               "needed" => 800,
               "eta_days" => eta
             } =
               m.diagnostics["learning"]["f"]["on"]

      assert eta == 40
      assert {:ok, %{status: :learning, current_model: 1}} = Policies.get(c.env, "pf")

      # enough units later: active on the next version
      assert {:ok, %{version: 2}} = Policies.fit(c.env, "pf", today: c.today, min_units: 50)
      assert {:ok, %{status: :active, current_model: 2}} = Policies.get(c.env, "pf")

      # a 14-day span requirement is not met by 10 days of first exposures
      assert {:ok, m3} = Policies.fit(c.env, "pf", today: c.today, min_units: 50, min_days: 14)
      assert m3.diagnostics["learning"]["f"]["on"]["reasons"] == ["min_days"]
    end

    test "a fit saved after a concurrent change writes the next version over the current row",
         c do
      p = create!(c, "pf", "f")
      learning!(p)
      assert {:ok, fit} = Policies.compute_fit(c.env, "pf", today: c.today, min_units: 50)

      # paused while the fit ran: the save keeps the pause; two saves of one fit get distinct versions
      assert {:ok, %{status: :paused}} = Policies.pause(c.env, "pf")
      assert {:ok, %{version: 1}} = Policies.save_fit(fit)
      assert {:ok, %{version: 2}} = Policies.save_fit(fit)
      assert {:ok, %{status: :paused, current_model: 2}} = Policies.get(c.env, "pf")

      assert {:ok, _} = Policies.delete(c.env, "pf")
      assert {:error, %{code: :not_found}} = Policies.save_fit(fit)
    end

    test "an SRM failure on the explore arm blocks the model", c do
      p = create!(c, "pg", "g")
      learning!(p)
      assert {:ok, m} = Policies.fit(c.env, "pg", today: c.today, min_units: 10)

      assert m.version == 1 and m.diagnostics["state"] == "blocked"

      assert %{"ok" => false, "units" => %{"on" => 80, "off" => 20}, "p" => p_value} =
               m.diagnostics["srm"]["g"]

      assert p_value < 0.001
      assert {:ok, %{status: :learning, current_model: nil}} = Policies.get(c.env, "pg")
      # still readable as the latest model
      assert {:ok, %{version: 1}} = Policies.model(c.env, "pg")
    end
  end

  describe "observational deltas" do
    test "add non-random switches with propensity weighting, overlap trimming and the bias flag",
         c do
      create!(c, "pf", "f", %{delta_source: "observational"})
      # 200 randomized units per arm are below 300: the observational estimate is used
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today, min_units: 300)

      assert m.biased and m.delta_source == :observational
      e = m.deltas["f"]["on"]
      assert e["source"] == "observational"

      prop = m.diagnostics["propensity"]["f"]["on"]
      assert prop["converged"] and length(prop["weights"]) == 2
      obs = group(c, [:explore, :experiment, :observed, :rollout])

      for k <- 0..1 do
        {delta, se, truth, naive, kept} = ipw_ref(obs, prop["weights"], prop["intercept"], k)
        assert close?(Enum.at(e["raw"], k), delta), "dim #{k}: #{inspect(e)}"
        assert close?(Enum.at(e["se"], k), se)
        assert close?(Enum.at(e["naive"], k), naive)
        assert e["n"] + e["n_control"] == kept

        # the confounded fixture: the adjusted estimate is closer to the true effect than the naive one
        assert abs(Enum.at(e["raw"], k) - truth) < abs(naive - truth), "dim #{k}"
      end

      assert %{"units" => units, "kept" => kept, "trimmed" => trimmed} =
               m.diagnostics["overlap"]["f"]["on"]

      assert units == length(obs) and kept + trimmed == units

      # MCP/REST: the model carries the badge
      assert {:ok, out} = Ops.run("policies.model", c.admin, %{env_id: c.env, id: "pf"})
      assert out.badge == "possibly biased (observational)" and out.deltas == m.deltas
    end

    test "randomized data wins when it alone reaches the minimum samples", c do
      create!(c, "pf", "f", %{delta_source: "observational"})
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today, min_units: 50)
      assert m.deltas["f"]["on"]["source"] == "randomized"
      refute m.biased
      assert m.diagnostics["propensity"] == %{}
    end
  end

  # ---- Ops ----

  describe "Ops" do
    test "create, validation, update by patch and preset, list, get", c do
      p = create!(c, "pf", "f")
      assert %{status: "draft", preset: "balanced", current_model: nil} = p
      assert [%{"flag" => "f", "control" => "off"}] = p.definition["candidates"]
      assert String.starts_with?(p.definition["space"], "bsp_")

      bad = fn definition ->
        Ops.run("policies.create", c.admin, %{
          env_id: c.env,
          key: "x",
          name: "x",
          definition: definition
        })
      end

      base = %{
        space: "core",
        candidates: [%{flag: "f", variants: ["off", "on"]}],
        targets: [%{key: "t", kind: "script"}]
      }

      assert {:error, %{code: :invalid_input, details: %{reason: "no_comparison_arm"}}} =
               bad.(Map.merge(base, %{explore_bp: 0, holdout_bp: 0}))

      assert {:error, %{details: %{path: "candidates/0/flag"}}} =
               bad.(%{base | candidates: [%{flag: "nope", variants: ["off", "on"]}]})

      assert {:error, %{details: %{path: "candidates/0/variants"}}} =
               bad.(%{base | candidates: [%{flag: "f", variants: ["off", "blue"]}]})

      assert {:error, %{details: %{path: "space"}}} = bad.(%{base | space: "nope"})

      assert {:ok,
              %{preset: "conservative", definition: %{"explore_bp" => 500, "holdout_bp" => 1000}}} =
               Ops.run("policies.update", c.admin, %{
                 env_id: c.env,
                 id: "pf",
                 preset: "conservative"
               })

      assert {:ok, %{preset: nil, definition: d}} =
               Ops.run("policies.update", c.admin, %{
                 env_id: c.env,
                 id: "pf",
                 explore_bp: 700,
                 delta_source: "observational",
                 target_weights: %{"buyer" => 2.5}
               })

      assert %{"explore_bp" => 700, "holdout_bp" => 1000, "delta_source" => "observational"} = d
      assert [%{"weight" => 2.5}] = d["targets"]

      assert {:error, %{details: %{path: "target_weights"}}} =
               Ops.run("policies.update", c.admin, %{
                 env_id: c.env,
                 id: "pf",
                 target_weights: %{"x" => 1}
               })

      assert {:error, %{details: %{reason: "no_comparison_arm"}}} =
               Ops.run("policies.update", c.admin, %{
                 env_id: c.env,
                 id: "pf",
                 explore_bp: 0,
                 holdout_bp: 0
               })

      assert {:ok, %{policies: [%{key: "pf"}], next: nil}} =
               Ops.run("policies.list", c.admin, %{env_id: c.env})

      assert {:ok, %{policies: []}} =
               Ops.run("policies.list", c.admin, %{env_id: c.env, status: "active"})

      assert {:ok, %{key: "pf"}} = Ops.run("policies.get", c.admin, %{env_id: c.env, id: p.id})

      assert {:ok, %{key: "pf"}} = Ops.run("policies.delete", c.admin, %{env_id: c.env, id: "pf"})

      assert {:error, %{code: :not_found}} =
               Ops.run("policies.get", c.admin, %{env_id: c.env, id: "pf"})
    end

    test "fit queues a job or runs with wait; models and model read the fits", c do
      create!(c, "pf", "f")

      assert {:ok, %{queued: true, model: nil}} =
               Ops.run("policies.fit", c.admin, %{env_id: c.env, id: "pf"})

      assert [%{args: %{"policy_id" => _}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Fit")

      assert {:ok,
              %{
                queued: false,
                model: %{version: 1, state: "learning", current: true, biased: false}
              }} =
               Ops.run("policies.fit", c.admin, %{env_id: c.env, id: "pf", wait: true})

      assert {:ok, %{models: [%{version: 1, badge: nil}], next: nil}} =
               Ops.run("policies.models", c.admin, %{env_id: c.env, id: "pf"})

      assert {:ok,
              %{version: 1, deltas: %{"f" => %{"on" => _}}, diagnostics: %{"state" => "learning"}}} =
               Ops.run("policies.model", c.admin, %{env_id: c.env, id: "pf", version: 1})

      assert {:error, %{code: :not_found}} =
               Ops.run("policies.model", c.admin, %{env_id: c.env, id: "pf", version: 9})
    end

    test "the daily cron queues learning and active policies with daily refit", c do
      p = create!(c, "pf", "f")
      create!(c, "pm", "g", %{refit: "manual"}) |> learning!()
      create!(c, "pd", "g")
      learning!(p)

      assert :ok = Policies.enqueue_due()

      jobs =
        Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Fit", select: j.args)

      assert jobs == [%{"policy_id" => p.id}]
    end

    test "deltas above the inline limit go to object storage and read back", c do
      root = Path.join(System.tmp_dir!(), "ket-pol-#{System.unique_integer([:positive])}")
      Application.put_env(:ket, Ket.Storage, root: root)
      Application.put_env(:ket, Policies, Application.get_env(:ket, Policies) ++ [inline_max: 10])

      on_exit(fn ->
        Application.delete_env(:ket, Ket.Storage)

        Application.put_env(
          :ket,
          Policies,
          Keyword.delete(Application.get_env(:ket, Policies), :inline_max)
        )

        File.rm_rf(root)
      end)

      create!(c, "pf", "f")
      assert {:ok, m} = Policies.fit(c.env, "pf", today: c.today)
      assert %{"$storage" => key} = Repo.get!(Policies.Model, m.id).deltas
      assert String.contains?(key, "/policy_models/")
      assert {:ok, %{deltas: %{"f" => %{"on" => %{"n" => _}}}}} = Policies.model(c.env, "pf")
    end
  end
end
