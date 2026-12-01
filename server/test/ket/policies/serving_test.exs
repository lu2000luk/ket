defmodule Ket.Policies.ServingTest do
  # Policy assignment and serving (05 §8.6.2, §8.6.4) against a fresh ClickHouse database migrated with the real
  # migrations: a two-flag policy with two weighted targets assigns 40 fixture users exactly as a direct (quadratic,
  # every combination) reference solver does; hysteresis and dwell, changed-only User Store writes, stale and
  # incremental runs, caps, cosine scoring; the `policy` flag rule (validation, step 7p in the evaluator); the
  # lifecycle, assignment, explain and preview Ops. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Behavior, Ops, Policies, Tenancy, UserKV}
  alias Ket.Flags.{Eval, Hash, Snapshot}
  alias Ket.Ingest.Rows
  alias Ket.Policies.{Score, Targets}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @day 86_400_000
  @dims ["evt:buy", "evt:visit"]
  @ctrl "off|off"
  # 05 §8.6.1 targets: buyer (weight 1) and engaged (weight 0.5), buys weighted 2
  @w [2.0, 1.0]
  @targets [
    %{a: 1.0, t: [2.0, 0.0], m: [1.0, 0.0]},
    %{a: 0.5, t: [0.5, 1.0], m: [1.0, 1.0]}
  ]
  @d1 %{
    "banner" => %{"ten" => {[0.6, -0.1], [0.05, 0.04]}, "twenty" => {[1.1, -0.35], [0.15, 0.1]}},
    "onb" => %{"on" => {[0.15, 0.45], [0.05, 0.05]}}
  }
  @d2 %{
    "banner" => %{"ten" => {[0.5, 0.05], [0.05, 0.04]}, "twenty" => {[1.3, -0.2], [0.1, 0.1]}},
    "onb" => %{"on" => {[0.3, 0.6], [0.05, 0.05]}}
  }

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

    for key <- ["onb", "other"] do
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

    # the space's model 1 and its vectors, written directly (no compute run)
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

    users =
      for i <- 0..9, {vis, j} <- Enum.with_index([-1.0, 0.25, 1.5, 2.75]) do
        app = "u#{i}_#{j}"
        usr = Ket.ID.derive_user(env.id, :app_user, app)
        %{app: app, usr: usr, u: uuid(usr, "usr"), v: [-2.0 + i * 0.5, vis]}
      end

    c = %{
      fx: Map.take(fx, [:backend, :db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      admin: admin,
      space: s.id,
      spaceu: uuid(s.id, "bsp"),
      bmodel: bmodel,
      users: users,
      ctx: %{conn: fx.w, database: fx.db, canon_fn: fx.canon, env_id: uuid(env.id, "env")}
    }

    vectors!(c, Enum.map(users, &{&1.u, &1.v, 1, 1}))
    c
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  # {user uuid, vec, model_version, version}
  defp vectors!(c, rows) do
    values =
      Enum.map_join(rows, ", ", fn {u, [a, b], mv, ver} ->
        "(toUUID('#{c.envu}'), toUUID('#{c.spaceu}'), #{mv}, today(), toUUID('#{u}'), [#{a}, #{b}], 0, #{ver})"
      end)

    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_behavior_vectors
      (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
    VALUES #{values}
    """)
  end

  defp create!(c, key, extra \\ %{}) do
    definition =
      Map.merge(
        %{
          space: "core",
          candidates: [
            %{flag: "banner", variants: ["off", "ten", "twenty"], cost: %{twenty: 0.4}},
            %{flag: "onb", variants: ["off", "on"]}
          ],
          targets: [
            %{key: "buyer", weight: 1, kind: "manual", dims: %{"evt:buy" => 2.0}},
            %{
              key: "engaged",
              weight: 0.5,
              kind: "manual",
              dims: %{"evt:visit" => 1.0, "evt:buy" => 0.5}
            }
          ],
          dim_weights: %{"evt:buy" => 2.0},
          explore_bp: 2000,
          holdout_bp: 2000,
          min_margin_z: 1.0,
          min_dwell_days: 7,
          hysteresis: 0.1,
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

  defp deltas(d) do
    Map.new(d, fn {f, vs} ->
      {f,
       Map.new(vs, fn {v, {delta, se}} ->
         {v,
          %{"exploitable" => true, "delta" => delta, "se" => se, "n" => 2000, "n_control" => 2000}}
       end)}
    end)
  end

  # a fitted model built like a fit does (targets, then scorers), made current; the policy becomes active
  defp model!(c, key, version, d) do
    {:ok, p} = Policies.get(c.env, key)
    {:ok, targets, seeds} = Targets.compute(p.definition, c.bmodel, c.ctx)

    {scorers, meta} =
      Score.build(p.definition, Policies.controls(p), deltas(d), @dims, targets, seeds)

    Repo.insert!(%Policies.Model{
      id: Ket.ID.generate("plm"),
      policy_id: p.id,
      version: version,
      space_model_version: 1,
      delta_source: :randomized,
      biased: false,
      deltas: deltas(d),
      scorers: scorers,
      diagnostics: %{"state" => "ready", "scoring" => meta},
      fitted_at: DateTime.utc_now()
    })

    Repo.update_all(from(x in Policies.Policy, where: x.id == ^p.id),
      set: [current_model: version, status: :active]
    )

    {scorers, meta}
  end

  # ---- the reference solver: S(a; v) directly over every combination ----

  defp s(v, d, lambda) do
    Enum.sum(
      for t <- @targets do
        t.a *
          Enum.sum(
            for k <- 0..1,
                do:
                  Enum.at(@w, k) * Enum.at(t.m, k) *
                    (Enum.at(v, k) + Enum.at(d, k) - Enum.at(t.t, k)) ** 2
          )
      end
    ) + lambda
  end

  defp combos(d) do
    for b <- ["off", "ten", "twenty"], o <- ["off", "on"], {b, o} != {"off", "off"} do
      parts =
        Enum.reject([b != "off" && d["banner"][b], o != "off" && d["onb"][o]], &(&1 == false))

      delta =
        Enum.reduce(parts, [0.0, 0.0], fn {x, _}, acc -> Enum.zip_with(acc, x, &(&1 + &2)) end)

      se2 =
        Enum.reduce(parts, [0.0, 0.0], fn {_, e}, acc ->
          Enum.zip_with(acc, e, &(&1 + &2 * &2))
        end)

      {"#{b}|#{o}", delta, se2, if(b == "twenty", do: 0.4, else: 0.0)}
    end
  end

  # %{key => {gain, sigma}} for every combination
  defp ref_scores(v, d) do
    Map.new(combos(d), fn {key, delta, se2, lambda} ->
      g = s(v, [0.0, 0.0], 0.0) - s(v, delta, lambda)
      grad = for k <- 0..1, do: dg(v, delta, k)
      {key, {g, :math.sqrt(Enum.sum(Enum.zip_with(grad, se2, &(&1 * &1 * &2))))}}
    end)
  end

  # ∂G/∂Δ_k = −2 Σ_j α_j w_k m_jk (v_k + Δ_k − t_jk)
  defp dg(v, delta, k) do
    terms =
      for t <- @targets,
          do:
            t.a * Enum.at(@w, k) * Enum.at(t.m, k) *
              (Enum.at(v, k) + Enum.at(delta, k) - Enum.at(t.t, k))

    -2 * Enum.sum(terms)
  end

  # the served key: the largest gain with gain > 0 and gain > z·σ, else control; `except` keys left out
  defp ref_best(v, d, except \\ []) do
    ref_scores(v, d)
    |> Enum.filter(fn {k, {g, sg}} -> g > 0 and g > sg and k not in except end)
    |> Enum.max_by(fn {_, {g, _}} -> g end, fn -> {@ctrl, {0.0, 0.0}} end)
  end

  defp gain(_v, _d, @ctrl), do: 0.0
  defp gain(v, d, key), do: elem(ref_scores(v, d)[key], 0)

  # ---- ClickHouse reads ----

  defp rows(c, run_ms) do
    %{rows: rows} =
      F.exec!(c.fx, """
      SELECT toString(user_id), arrayStringConcat([assignment['banner'], assignment['onb']], '|'), margin, changed
      FROM #{c.fx.db}.policy_assignments
      WHERE env_id = toUUID('#{c.envu}') AND ts = fromUnixTimestamp64Milli(#{run_ms}, 'UTC')
      """)

    Map.new(rows, fn [u, k, m, ch] -> {u, %{key: k, margin: m, changed: ch == 1}} end)
  end

  defp kv(c, usr, key \\ "pg") do
    {:ok, e} = UserKV.get(c.env, usr, "$policy." <> key)
    e && e.value
  end

  defp key_of(a), do: "#{a["banner"]}|#{a["onb"]}"

  # ---- assignment ----

  describe "assignment runs" do
    test "a multi-target weighted policy assigns every user as the reference solver does", c do
      p = create!(c, "pg")
      {scorers, meta} = model!(c, "pg", 1, @d1)
      assert meta["assignments"] == 5 and length(scorers) == 5
      assert Enum.map(meta["targets"], & &1["key"]) == ["buyer", "engaged"]

      t0 = System.os_time(:millisecond)

      assert {:ok, %{mode: :full, model: 1, scored: 40, changed: changed, written: changed}} =
               Policies.assign(c.env, "pg", now_ms: t0)

      got = rows(c, t0)
      expected = Map.new(c.users, fn u -> {u.u, ref_best(u.v, @d1)} end)
      assert length(Enum.uniq(Enum.map(Map.values(expected), &elem(&1, 0)))) >= 4

      for u <- c.users do
        {key, {g, _}} = expected[u.u]
        assert got[u.u].key == key, "#{inspect(u.v)}: #{got[u.u].key} != #{key}"
        assert_in_delta got[u.u].margin, g, 1.0e-4
        assert got[u.u].changed == (key != @ctrl)

        # only changed users get a User Store entry
        case kv(c, u.usr) do
          nil -> assert key == @ctrl
          v -> assert %{"m" => 1, "at" => ^t0, "a" => ^key} = Map.update!(v, "a", &key_of/1)
        end
      end

      assert changed == Enum.count(expected, fn {_, {k, _}} -> k != @ctrl end)

      assert {:ok, %{assigned_model: 1, assigned_at: at, assign_watermark: 1}} =
               Policies.get(c.env, p.id)

      assert DateTime.to_unix(at, :millisecond) == t0
    end

    test "hysteresis: no switch before min_dwell_days, then only when the new margin is 10 % better",
         c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)
      t0 = System.os_time(:millisecond)
      {:ok, _} = Policies.assign(c.env, "pg", now_ms: t0)
      first = Map.new(c.users, fn u -> {u.u, elem(ref_best(u.v, @d1), 0)} end)

      # a new model a day later: everyone keeps their assignment (dwell), nothing is rewritten
      model!(c, "pg", 2, @d2)
      t1 = t0 + @day

      assert {:ok, %{model: 2, mode: :full, changed: 0, written: 0}} =
               Policies.assign(c.env, "pg", now_ms: t1)

      assert Enum.all?(rows(c, t1), fn {u, r} -> r.key == first[u] end)

      # past the dwell: a user switches when the new best beats the current one (under model 2) by 10 %
      t2 = t0 + 8 * @day

      assert {:ok, %{changed: changed, written: changed}} =
               Policies.assign(c.env, "pg", now_ms: t2)

      got = rows(c, t2)

      expect =
        Map.new(c.users, fn u ->
          {best, {gnew, _}} = ref_best(u.v, @d2)
          gcur = gain(u.v, @d2, first[u.u])
          {u.u, if(gnew >= gcur + 0.1 * abs(gcur), do: best, else: first[u.u])}
        end)

      for u <- c.users do
        assert got[u.u].key == expect[u.u], inspect(u.v)
        assert got[u.u].changed == (expect[u.u] != first[u.u])

        # a switched user's entry is from this run, a kept one's from the first
        case kv(c, u.usr) do
          nil -> assert expect[u.u] == @ctrl and first[u.u] == @ctrl
          v -> assert v["at"] == if(expect[u.u] != first[u.u], do: t2, else: t0)
        end
      end

      assert changed == Enum.count(c.users, &(expect[&1.u] != first[&1.u]))
      assert changed > 0
    end

    test "incremental runs score only new vectors; full runs return lost users to control", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)
      t0 = System.os_time(:millisecond)
      {:ok, %{scored: 40}} = Policies.assign(c.env, "pg", now_ms: t0)

      # one personalized user loses their vector (a newer row of another model), one new user appears
      lost = Enum.find(c.users, &(elem(ref_best(&1.v, @d1), 0) != @ctrl))
      new_usr = Ket.ID.derive_user(c.env, :app_user, "newcomer")
      vectors!(c, [{lost.u, lost.v, 9, 2}, {uuid(new_usr, "usr"), [-2.0, -1.0], 1, 3}])

      t1 = t0 + @day

      assert {:ok, %{mode: :incremental, scored: 1, watermark: 3}} =
               Policies.assign(c.env, "pg", mode: :incremental, now_ms: t1)

      assert Map.keys(rows(c, t1)) == [uuid(new_usr, "usr")]

      t2 = t0 + 2 * @day
      assert {:ok, %{mode: :full, scored: 41}} = Policies.assign(c.env, "pg", now_ms: t2)
      assert %{key: @ctrl, changed: true} = rows(c, t2)[lost.u]
      assert %{"a" => %{"banner" => "off", "onb" => "off"}, "at" => ^t2} = kv(c, lost.usr)
    end

    test "caps: past the cap (by margin) users take their best assignment without the capped variant",
         c do
      create!(c, "pc", %{caps: %{"banner.twenty" => 0.25}})
      model!(c, "pc", 1, @d1)
      t0 = System.os_time(:millisecond)
      {:ok, %{scored: 40}} = Policies.assign(c.env, "pc", now_ms: t0)
      got = rows(c, t0)

      twenty? = &String.starts_with?(&1, "twenty")
      wants = for u <- c.users, {k, {g, _}} = ref_best(u.v, @d1), twenty?.(k), do: {u, g}
      assert length(wants) > 10
      {keep, over} = wants |> Enum.sort_by(fn {_, g} -> -g end) |> Enum.split(10)

      for {u, _} <- keep, do: assert(twenty?.(got[u.u].key))

      for {u, _} <- over do
        {alt, _} = ref_best(u.v, @d1, ["twenty|off", "twenty|on"])
        assert got[u.u].key == alt
      end

      # the preview applies the same caps
      assert {:ok, %{caps: %{"banner.twenty" => %{cap: 0.25, served: served, wanted: wanted}}}} =
               Ops.run("policies.preview", c.admin, %{env_id: c.env, id: "pc", sample: 1000})

      assert served == 0.25 and wanted == length(wants) / 40
    end

    test "cosine policies are scored in ClickHouse like the Elixir scorer", c do
      create!(c, "pcos", %{distance: "cosine"})
      {scorers, meta} = model!(c, "pcos", 1, @d1)
      compiled = Score.compile(scorers, meta)
      t0 = System.os_time(:millisecond)
      {:ok, %{scored: 40}} = Policies.assign(c.env, "pcos", now_ms: t0)
      got = rows(c, t0)

      for u <- c.users do
        best = Score.pick(Score.scores(compiled, u.v, 0), 1.0)
        assert got[u.u].key == ((best && best.key) || @ctrl), inspect(u.v)
        if best, do: assert_in_delta(got[u.u].margin, best.margin, 1.0e-4)
      end
    end

    test "needs a model in the space's current model version", c do
      create!(c, "pg")
      assert {:error, %{code: :conflict}} = Policies.assign(c.env, "pg")
      model!(c, "pg", 1, @d1)

      Repo.update_all(from(s in Behavior.State, where: s.space_id == ^c.space),
        set: [model_version: 2]
      )

      assert {:error, %{code: :conflict, details: %{space_model_version: 2}}} =
               Policies.assign(c.env, "pg")
    end

    test "a user whose User Store entry can never be written is skipped, the run still lands",
         c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)
      full = Enum.find(c.users, fn u -> elem(ref_best(u.v, @d1), 0) != @ctrl end)

      # fill the user to 10 bytes under the 1 MiB User Store cap: the policy entry cannot fit
      for i <- 0..63,
          do:
            {:ok, _} =
              UserKV.put_reserved(c.env, full.usr, "$f#{i + 10}", String.duplicate("x", 16_000))

      {:ok, _} = UserKV.put_reserved(c.env, full.usr, "$g", String.duplicate("x", 16_000))
      {:ok, _} = UserKV.put_reserved(c.env, full.usr, "$h", String.duplicate("x", 8_170))

      assert {:ok, %{changed: changed, written: written, skipped: 1}} =
               Policies.assign(c.env, "pg")

      assert written == changed - 1
      assert kv(c, full.usr) == nil
      assert {:ok, %{assigned_model: 1}} = Policies.get(c.env, "pg")
    end

    test "policies.assign queues a job or runs with wait", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)

      assert {:ok, %{queued: true, run: nil}} =
               Ops.run("policies.assign", c.admin, %{env_id: c.env, id: "pg"})

      assert [%{args: %{"mode" => "full"}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Assign")

      assert {:ok, %{queued: false, busy: false, run: %{scored: 40, mode: "full", model: 1}}} =
               Ops.run("policies.assign", c.admin, %{env_id: c.env, id: "pg", wait: true})

      # the hourly cron: incremental once the model was assigned
      Repo.delete_all(Oban.Job)
      assert :ok = Policies.enqueue_assign_due()

      assert [%{args: %{"mode" => "incremental"}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Assign")
    end
  end

  # ---- serving ----

  defp rule!(c, flag, rules) do
    with {:ok, f} <-
           Ops.run("flags.update", c.admin, %{"env_id" => c.env, "key" => flag, "rules" => rules}),
         {:ok, _} <-
           Ops.run("flags.toggle", c.admin, %{"env_id" => c.env, "key" => flag, "enabled" => true}),
         do: {:ok, f}
  end

  defp serve(c, app) do
    {:ok, v, loaded} = Snapshot.compile(c.env)

    {:ok, _, %{"banner" => r}} =
      Snapshot.evaluate_all(c.env, %{"user" => %{"appId" => app}},
        keys: ["banner"],
        loaded: {v, loaded}
      )

    r
  end

  describe "the policy rule" do
    test "is validated against the policy and makes the flag server-evaluated", c do
      create!(c, "pg")

      assert {:ok, f} =
               rule!(c, "banner", [
                 %{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}
               ])

      assert [%{"policy" => %{"id" => "pol_" <> _, "fallback" => "off"}}] = f.rules
      assert f.locality == :server

      bad = [
        {[%{"policy" => %{"id" => "nope", "fallback" => "off"}}], "rules[0].policy.id"},
        {[%{"policy" => %{"id" => "pg", "fallback" => "blue"}}], "rules[0].policy.fallback"},
        {[%{"policy" => %{"id" => "pg", "fallback" => "off"}, "serve" => "ten"}], "rules[0]"},
        {[%{"policy" => %{"id" => "pg"}, "split" => [["off", 100_000]]}], "rules[0]"}
      ]

      for {rules, path} <- bad do
        assert {:error, %{code: :invalid_input, details: %{errors: [%{path: ^path}]}}} =
                 rule!(c, "banner", rules)
      end

      # a flag the policy does not list
      assert {:error, %{details: %{errors: [%{path: "rules[0].policy.id", message: msg}]}}} =
               rule!(c, "other", [%{"policy" => %{"id" => "pg", "fallback" => "off"}}])

      assert msg =~ "does not list flag other"
    end

    test "step 7p: holdout, explore, the stored assignment, learning, pause and halt", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)

      {:ok, _} =
        rule!(c, "banner", [%{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}])

      {:ok, p} = Policies.get(c.env, "pg")
      {:ok, _} = Policies.assign(c.env, "pg")

      arms =
        for u <- c.users do
          b = Hash.bucket(p.salt, "x", u.app)
          r = serve(c, u.app)

          cond do
            b < 2000 * 10 ->
              assert {r.variant, r.reason_detail, r.rule_id} == {"off", "POLICY_HOLDOUT", "r1"}
              :holdout

            b < 4000 * 10 ->
              n = div(Hash.bucket(p.salt, "v:banner", u.app) * 3, 100_000)

              assert {r.variant, r.reason, r.rule_id} ==
                       {Enum.at(~w(off ten twenty), n), "SPLIT", "r1#explore"}

              :explore

            true ->
              case kv(c, u.usr) do
                nil ->
                  assert {r.variant, r.reason_detail} == {"off", "POLICY_LEARNING"}

                %{"a" => a} ->
                  assert {r.variant, r.reason, r.reason_detail, r.policy_model} ==
                           {a["banner"], "TARGETING_MATCH", "POLICY", 1}
              end

              :exploit
          end
        end

      assert :exploit in arms

      exploit =
        Enum.find(c.users, &(Hash.bucket(p.salt, "x", &1.app) >= 40_000 and kv(c, &1.usr)))

      # the served result carries the deciding model into exposures (05 §7.1)
      r = serve(c, exploit.app)
      assert Eval.Result.json(r)["policyModel"] == 1

      ev =
        {"$flag_exposure", 1_800_000_000_000, nil, exploit.app, nil, nil, 0,
         Ecto.UUID.bingenerate(),
         Jason.encode!(%{
           "$flag" => "banner",
           "$variant" => r.variant,
           "$policy_model" => 1,
           "$reason_detail" => "POLICY"
         }), nil, nil, [], [], true}

      [row] = Rows.rows(:flag_exposures, c.env, ev)
      cols = Rows.columns(:flag_exposures) |> Enum.zip(row) |> Map.new()
      assert %{"policy_model" => 1, "reason_detail" => "POLICY"} = cols

      # paused or halted: the fallback for everyone
      {:ok, %{status: "paused"}} = Ops.run("policies.pause", c.admin, %{env_id: c.env, id: "pg"})
      assert %{variant: "off", reason_detail: "POLICY_OFF"} = serve(c, exploit.app)
      {:ok, %{status: "active"}} = Ops.run("policies.resume", c.admin, %{env_id: c.env, id: "pg"})
      assert %{reason_detail: "POLICY"} = serve(c, exploit.app)

      {:ok, %{status: "halted", halt_reason: %{"reason" => "manual", "note" => "refunds"}}} =
        Ops.run("policies.halt", c.admin, %{env_id: c.env, id: "pg", note: "refunds"})

      assert %{variant: "off", reason_detail: "POLICY_OFF"} = serve(c, exploit.app)

      # learning: explore and holdout run, nobody gets an assignment
      {:ok, %{status: "active"}} = Ops.run("policies.resume", c.admin, %{env_id: c.env, id: "pg"})
      Repo.update_all(from(x in Policies.Policy, where: x.id == ^p.id), set: [status: :learning])
      assert %{variant: "off", reason_detail: "POLICY_LEARNING"} = serve(c, exploit.app)

      # exclude: a KEX guard that serves the fallback
      {:ok, _} =
        Ops.run("policies.update", c.admin, %{
          env_id: c.env,
          id: "pg",
          definition: Map.put(p.definition, "exclude", "user.appId == '#{exploit.app}'")
        })

      Repo.update_all(from(x in Policies.Policy, where: x.id == ^p.id), set: [status: :active])
      assert %{variant: "off", reason_detail: "POLICY_OFF"} = serve(c, exploit.app)

      # flags.explain traces the policy step
      {:ok, %{steps: steps}} =
        Ops.run("flags.explain", c.admin, %{
          env_id: c.env,
          key: "banner",
          app_user_id: exploit.app
        })

      assert %{step: "rule", policy: "pg", arm: "off", outcome: "match"} = List.last(steps)
    end

    test "the explore arm never serves a candidate variant the flag lost", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)

      {:ok, _} =
        rule!(c, "banner", [%{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}])

      {:ok, _} =
        Ops.run("flags.update_definition", c.admin, %{
          "project_id" => c.prj.id,
          "key" => "banner",
          "variants" => [
            %{"key" => "off", "value" => "none"},
            %{"key" => "ten", "value" => "10%"}
          ]
        })

      explored = for u <- c.users, r = serve(c, u.app), r.reason == "SPLIT", do: r.variant
      assert explored != [] and Enum.all?(explored, &(&1 in ["off", "ten"]))
    end
  end

  describe "lifecycle and read Ops" do
    test "start, pause, resume, halt transitions and conflicts", c do
      create!(c, "pg")

      assert {:ok, %{status: "learning"}} =
               Ops.run("policies.start", c.admin, %{env_id: c.env, id: "pg"})

      assert {:error, %{code: :conflict}} =
               Ops.run("policies.start", c.admin, %{env_id: c.env, id: "pg"})

      assert {:error, %{code: :conflict}} =
               Ops.run("policies.resume", c.admin, %{env_id: c.env, id: "pg"})

      assert {:ok, %{status: "paused"}} =
               Ops.run("policies.pause", c.admin, %{env_id: c.env, id: "pg"})

      model!(c, "pg", 1, @d1)
      Repo.update_all(from(x in Policies.Policy, where: x.key == "pg"), set: [status: :paused])
      # a ready model: resuming makes it active and queues the assignment run it serves from
      Repo.delete_all(Oban.Job)

      assert {:ok, %{status: "active"}} =
               Ops.run("policies.resume", c.admin, %{env_id: c.env, id: "pg"})

      assert [%{args: %{"mode" => "full"}}] =
               Repo.all(from j in Oban.Job, where: j.worker == "Ket.Policies.Jobs.Assign")
    end

    test "a fit that finishes after a halt keeps the policy halted", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)
      {:ok, stale} = Policies.get(c.env, "pg")
      {:ok, %{status: "halted"}} = Ops.run("policies.halt", c.admin, %{env_id: c.env, id: "pg"})

      attrs = %{
        space_model_version: 1,
        delta_source: :randomized,
        biased: false,
        deltas: deltas(@d1),
        scorers: [],
        diagnostics: %{"state" => "ready"}
      }

      assert {:ok, %{version: 2}} =
               Policies.save_fit(%{policy: stale, attrs: attrs, now: DateTime.utc_now()})

      assert {:ok, %{status: :halted, current_model: 2, halt_reason: %{"reason" => "manual"}}} =
               Policies.get(c.env, "pg")
    end

    test "assignment, explain and preview", c do
      create!(c, "pg")
      model!(c, "pg", 1, @d1)

      {:ok, _} =
        rule!(c, "banner", [%{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}])

      {:ok, _} =
        rule!(c, "onb", [%{"expr" => "true", "policy" => %{"id" => "pg", "fallback" => "off"}}])

      {:ok, _} = Policies.assign(c.env, "pg")
      {:ok, p} = Policies.get(c.env, "pg")

      u = Enum.find(c.users, &(elem(ref_best(&1.v, @d1), 0) != @ctrl))
      {key, {g, _}} = ref_best(u.v, @d1)

      assert {:ok, %{assignment: a, model_version: 1, row: %{margin: m, changed: true}}} =
               Ops.run("policies.assignment", c.admin, %{
                 env_id: c.env,
                 id: "pg",
                 app_user_id: u.app
               })

      assert key_of(a) == key and abs(m - g) < 1.0e-4

      assert {:ok, %{assignment: nil, row: nil}} =
               Ops.run("policies.assignment", c.admin, %{
                 env_id: c.env,
                 id: "pg",
                 app_user_id: "nobody"
               })

      assert {:ok, e} =
               Ops.run("policies.explain", c.admin, %{env_id: c.env, id: "pg", user_id: u.usr})

      assert key_of(e.choice) == key and e.biased == false and e.model_version == 1
      assert %{key: ^key} = Enum.find(e.scores, & &1.passes)
      assert e.scores == Enum.sort_by(e.scores, &(-&1.margin))
      assert %{cluster: 0, model_version: 1} = e.vector

      # by app id: the bucket arm and the served flags
      {:ok, e2} =
        Ops.run("policies.explain", c.admin, %{env_id: c.env, id: "pg", app_user_id: u.app})

      b = Hash.bucket(p.salt, "x", u.app)

      expected =
        cond do
          b < 20_000 -> {"holdout", "holdout"}
          b < 40_000 -> {"explore", "explore"}
          true -> {"exploit", "policy"}
        end

      assert {e2.arm, e2.reason} == expected
      assert Map.keys(e2.served) == ["banner", "onb"]

      # preview: the personalized share of the whole fixture
      {:ok, pv} = Ops.run("policies.preview", c.admin, %{env_id: c.env, id: "pg", sample: 1000})
      personalized = Enum.count(c.users, &(elem(ref_best(&1.v, @d1), 0) != @ctrl)) / 40
      assert pv.sample == 40 and pv.personalized == personalized

      assert pv.arms.holdout == 0.2 and pv.arms.explore == 0.2 and
               abs(pv.arms.exploit - 0.6) < 1.0e-9

      # a stricter margin threshold personalizes fewer users
      {:ok, strict} =
        Ops.run("policies.preview", c.admin, %{
          env_id: c.env,
          id: "pg",
          sample: 1000,
          min_margin_z: 10
        })

      assert strict.personalized <= pv.personalized
    end
  end
end
