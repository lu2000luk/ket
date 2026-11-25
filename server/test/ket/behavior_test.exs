defmodule Ket.BehaviorTest do
  # Behavior spaces (app DB, through the Ops) and vector runs against a fresh ClickHouse database migrated with the
  # real migrations. The vectors are checked against a reference computation in Elixir over the same fixture
  # (02 §9.6 formulas): raw rates, log1p z-scores with population statistics, tf-idf with L2 rows, and the PCA
  # projection and nearest centroid with the stored artifacts. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Behavior, Ops, Tenancy}
  alias Ket.Behavior.{Definition, Model}
  alias Ket.Behavior.Jobs.Compute, as: Job
  alias Ket.Flags.Hash
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @tol 1.0e-4

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Behavior, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Behavior)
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

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    %{
      fx: Map.take(fx, [:db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id},
      today: Date.utc_today()
    }
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  defp ts(c, days_ago, time \\ "10:00:00"), do: "#{Date.add(c.today, -days_ago)} #{time}"

  # a UUIDv7 whose time is the session start `ts` (UTC), as the SDK's is; the runs pre-filter sessions by it
  defp v7(ts, n) do
    ms =
      ts
      |> NaiveDateTime.from_iso8601!()
      |> DateTime.from_naive!("Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    <<a::binary-8, b::binary-4>> = ms |> Integer.to_string(16) |> String.pad_leading(12, "0")
    "#{a}-#{b}-7000-8000-" <> String.pad_leading(Integer.to_string(n, 16), 12, "0")
  end

  # ---- fixture ----

  # U1: 2 purchases (revenue 150), 3 views (two in one 30 s session), 1 click; U7 (one view) is merged into U1.
  # U2: 1 view, a one-event session (a bounce), plan "free". U3: 1 purchase (revenue 20), 4 excluded $pageview,
  # plan "pro", discount 12.5. U4: 2 clicks in the window, 1 before it. U5: only an event before the window.
  defp seed(c) do
    F.events(c.fx, [
      {"e1", 1, "purchase", ts(c, 1), env: c.envu, props: %{"revenue" => 100}},
      {"e2", 1, "purchase", ts(c, 2), env: c.envu, props: %{"revenue" => 50}},
      {"e3", 1, "view", ts(c, 1), env: c.envu, session: v7(ts(c, 1), 11)},
      {"e4", 1, "view", ts(c, 1, "10:00:30"), env: c.envu, session: v7(ts(c, 1), 11)},
      {"e5", 1, "view", ts(c, 1, "11:00:00"), env: c.envu},
      {"e6", 1, "click", ts(c, 3), env: c.envu},
      {"e7", 7, "view", ts(c, 1), env: c.envu},
      {"e8", 2, "view", ts(c, 2), env: c.envu, session: v7(ts(c, 2), 12)},
      {"e9", 3, "purchase", ts(c, 5), env: c.envu, props: %{"revenue" => 20}},
      {"e10", 3, "$pageview", ts(c, 1), env: c.envu},
      {"e11", 3, "$pageview", ts(c, 1, "10:01:00"), env: c.envu},
      {"e12", 3, "$pageview", ts(c, 1, "10:02:00"), env: c.envu},
      {"e13", 3, "$pageview", ts(c, 1, "10:03:00"), env: c.envu},
      {"e14", 4, "click", ts(c, 1), env: c.envu},
      {"e15", 4, "click", ts(c, 1, "12:00:00"), env: c.envu},
      {"e16", 4, "click", ts(c, 20), env: c.envu},
      {"e17", 5, "view", ts(c, 20), env: c.envu}
    ])

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(7)}'), toUUID('#{F.uuid(1)}'), 'x', 'identify', 1, 0, now64(3)
    """)

    Ch.query!(c.fx.w, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

    for {u, k, v} <- [{2, "plan", ~s("free")}, {3, "plan", ~s("pro")}, {3, "discount", "12.5"}] do
      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.user_kv_changes (env_id, ts, user_id, key, value, version, actor)
      VALUES (toUUID('#{c.envu}'), now64(3), toUUID('#{F.uuid(u)}'), '#{k}', '#{v}', 1, 'test')
      """)
    end
  end

  @features [
    %{kind: "event_rate", event: "purchase"},
    %{kind: "event_rate", event: "view"},
    %{kind: "event_hash", buckets: 3, exclude: ["$pageview"]},
    %{kind: "property_sum", event: "purchase", property: "revenue"},
    %{kind: "session", metric: "sessions_per_day"},
    %{kind: "session", metric: "avg_duration_s"},
    %{kind: "session", metric: "bounce_rate"},
    %{kind: "session", metric: "active_days"},
    %{kind: "kv", key: "plan", encode: "onehot", values: ["free", "pro", "team"]},
    %{kind: "kv", key: "discount", encode: "number"}
  ]

  # the raw dims per canonical user, scaled (rates per day of the 7-day window)
  defp reference_raw do
    b = "click" |> Hash.murmur3() |> rem(3)
    d = 1 / 7
    hash = fn n -> Enum.map(0..2, &bucket(&1, b, n * d)) end

    %{
      1 => [2 * d, 4 * d] ++ hash.(1) ++ [150 * d, 1 * d, 30.0, 0.0, 3.0, 0.0, 0.0, 0.0, 0.0],
      2 => [0.0, 1 * d] ++ hash.(0) ++ [0.0, 1 * d, 0.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0],
      3 => [1 * d, 0.0] ++ hash.(0) ++ [20 * d, 0.0, 0.0, 0.0, 2.0, 0.0, 1.0, 0.0, 12.5],
      4 => [0.0, 0.0] ++ hash.(2) ++ [0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0]
    }
  end

  defp bucket(b, b, v), do: v
  defp bucket(_i, _b, _v), do: 0.0

  defp slog(v), do: if(v < 0, do: -:math.log(1 - v), else: :math.log(1 + v))

  defp zscores(raw) do
    f = Map.new(raw, fn {u, r} -> {u, Enum.map(r, &slog/1)} end)
    rows = Map.values(f)
    n = length(rows)
    mu = rows |> Enum.zip_with(& &1) |> Enum.map(&(Enum.sum(&1) / n))

    sd =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.zip(mu)
      |> Enum.map(fn {col, m} ->
        s = :math.sqrt(Enum.sum(Enum.map(col, &((&1 - m) ** 2))) / n)
        if s > 0, do: s, else: 1.0
      end)

    z =
      Map.new(f, fn {u, row} ->
        {u, Enum.zip_with([row, mu, sd], fn [v, m, s] -> (v - m) / s end)}
      end)

    {z, mu, sd}
  end

  defp close!(got, want, what) do
    assert length(got) == length(want), "#{what}: #{inspect(got)} vs #{inspect(want)}"

    for {g, w} <- Enum.zip(got, want),
        do:
          assert(
            abs(g - w) <= @tol * max(1.0, abs(w)),
            "#{what}: #{inspect(got)} vs #{inspect(want)}"
          )
  end

  defp create!(c, attrs) do
    {:ok, s} =
      Ops.run(
        "behavior_spaces.create",
        c.admin,
        Map.merge(%{project_id: c.prj.id, name: "Space"}, attrs)
      )

    {:ok, space} = Behavior.get(c.prj.id, s.id)
    space
  end

  defp vectors!(c, space) do
    {:ok, %{vectors: vs}} = Behavior.vectors(c.env, space, limit: 1000)
    Map.new(vs, &{&1.user_id, &1})
  end

  # ---- definitions ----

  describe "definitions" do
    test "normalize with defaults and name every dim" do
      {:ok, d} = Definition.check(%{features: @features})

      assert %{
               "window_days" => 28,
               "transform" => "log1p_zscore",
               "reduce" => %{"kind" => "none"},
               "clusters" => 0,
               "sample" => 100_000,
               "min_events" => 1
             } = d

      assert Definition.names(d) == [
               "evt:purchase",
               "evt:view",
               "hash:0",
               "hash:1",
               "hash:2",
               "sum:purchase.revenue",
               "ses:sessions_per_day",
               "ses:avg_duration_s",
               "ses:bounce_rate",
               "ses:active_days",
               "kv:plan=free",
               "kv:plan=pro",
               "kv:plan=team",
               "kv:discount"
             ]

      assert Definition.out_dims(d) == 14
      {:ok, p} = Definition.check(%{features: @features, reduce: %{kind: "pca", dims: 3}})
      assert Definition.out_dims(p) == 3
      assert Definition.hash(d) == Definition.hash(elem(Definition.check(d), 1))
      refute Definition.hash(d) == Definition.hash(p)
    end

    test "refuse what cannot be computed" do
      for {d, path} <- [
            {%{features: []}, "features"},
            {%{features: [%{kind: "nope"}]}, "features/0/kind"},
            {%{features: [%{kind: "computed", key: "engagement_score"}]}, "features/0/kind"},
            {%{features: [%{kind: "event_rate", event: "a"}, %{kind: "event_rate", event: "a"}]},
             "features"},
            {%{
               features: [
                 %{kind: "event_hash", buckets: 200},
                 %{kind: "event_hash", buckets: 100}
               ]
             }, "features"},
            {%{features: [%{kind: "event_hash", buckets: 257}]}, "features/0/buckets"},
            {%{features: [%{kind: "session", metric: "nope"}]}, "features/0/metric"},
            {%{features: [%{kind: "kv", key: "$flags.x", encode: "number"}]}, "features/0/key"},
            {%{features: [%{kind: "kv", key: "p", encode: "onehot"}]}, "features/0/values"},
            {%{features: [%{kind: "property_sum", event: "e", property: "a`b"}]},
             "features/0/property"},
            {%{features: [%{kind: "event_rate", event: "a"}], reduce: %{kind: "pca", dims: 2}},
             "reduce/dims"},
            {%{features: [%{kind: "event_rate", event: "a"}], clusters: 65}, "clusters"},
            {%{features: [%{kind: "event_rate", event: "a"}], transform: "x"}, "transform"},
            {%{features: [%{kind: "event_rate", event: "a"}], extra: 1}, "extra"},
            {%{features: [%{kind: "event_rate", event: "a", x: 1}]}, "features/0/x"}
          ] do
        assert {:error, %{code: :invalid_input, details: %{path: ^path}}} = Definition.check(d),
               inspect(d)
      end
    end
  end

  # ---- Ops ----

  describe "Ops" do
    test "create, get by key or id, list, update, delete; jobs are queued", c do
      {:ok, s} =
        Ops.run("behavior_spaces.create", c.admin, %{
          project_id: c.prj.id,
          key: "core",
          name: "Core",
          definition: %{features: [%{kind: "event_rate", event: "purchase"}]}
        })

      assert s.dims == ["evt:purchase"] and s.out_dims == 1
      assert [%{args: %{"env_id" => env, "mode" => "full"}}] = jobs()
      assert env == c.env

      assert {:error, %{code: :conflict}} =
               Ops.run("behavior_spaces.create", c.admin, %{
                 project_id: c.prj.id,
                 key: "core",
                 name: "Again",
                 definition: %{features: [%{kind: "event_rate", event: "x"}]}
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("behavior_spaces.create", c.admin, %{
                 project_id: c.prj.id,
                 key: "Bad Key",
                 name: "x",
                 definition: %{features: [%{kind: "event_rate", event: "x"}]}
               })

      assert {:ok, %{id: id}} =
               Ops.run("behavior_spaces.get", c.admin, %{project_id: c.prj.id, id: "core"})

      assert {:ok, %{key: "core"}} =
               Ops.run("behavior_spaces.get", c.admin, %{project_id: c.prj.id, id: id})

      {:ok, _} =
        Ops.run("behavior_spaces.create", c.admin, %{
          project_id: c.prj.id,
          key: "second",
          name: "Second",
          definition: %{features: [%{kind: "session", metric: "active_days"}]}
        })

      assert {:ok, %{behavior_spaces: [%{key: "core"}], next: next}} =
               Ops.run("behavior_spaces.list", c.admin, %{project_id: c.prj.id, limit: 1})

      assert {:ok, %{behavior_spaces: [%{key: "second"}], next: nil}} =
               Ops.run("behavior_spaces.list", c.admin, %{project_id: c.prj.id, after: next})

      Repo.delete_all(Oban.Job)

      assert {:ok, %{name: "Renamed"}} =
               Ops.run("behavior_spaces.update", c.admin, %{
                 project_id: c.prj.id,
                 id: "core",
                 name: "Renamed"
               })

      assert jobs() == []

      assert {:ok, %{dims: ["evt:purchase", "evt:view"]}} =
               Ops.run("behavior_spaces.update", c.admin, %{
                 project_id: c.prj.id,
                 id: "core",
                 definition: %{
                   features: [
                     %{kind: "event_rate", event: "purchase"},
                     %{kind: "event_rate", event: "view"}
                   ]
                 }
               })

      assert [_] = jobs()

      assert {:ok, %{queued: true, new_model: true}} =
               Ops.run("behavior_spaces.recompute", c.admin, %{
                 env_id: c.env,
                 id: "core",
                 new_model: true
               })

      assert {:ok, %{state: nil, model: nil}} =
               Ops.run("behavior_spaces.status", c.admin, %{env_id: c.env, id: "core"})

      assert {:ok, %{key: "core"}} =
               Ops.run("behavior_spaces.delete", c.admin, %{project_id: c.prj.id, id: "core"})

      assert {:error, %{code: :not_found}} =
               Ops.run("behavior_spaces.get", c.admin, %{project_id: c.prj.id, id: "core"})

      # the key is free again
      assert {:ok, _} =
               Ops.run("behavior_spaces.create", c.admin, %{
                 project_id: c.prj.id,
                 key: "core",
                 name: "Core 2",
                 definition: %{features: [%{kind: "event_rate", event: "purchase"}]}
               })
    end

    test "the crons queue one run per env of every live space", c do
      _ = create!(c, %{key: "a", definition: %{features: [%{kind: "event_rate", event: "a"}]}})
      Repo.delete_all(Oban.Job)
      assert :ok = Job.perform(%Oban.Job{args: %{"mode" => "incremental"}})

      assert [%{args: %{"mode" => "incremental", "env_id" => env}}] = jobs()
      assert env == c.env
    end
  end

  defp jobs, do: Repo.all(from j in Oban.Job, where: j.worker == "Ket.Behavior.Jobs.Compute")

  # ---- runs against the reference ----

  describe "runs" do
    setup c do
      seed(c)
      :ok
    end

    test "log1p_zscore vectors match the reference; frozen stats; incremental; status and Ops",
         c do
      s = create!(c, %{key: "core", definition: %{window_days: 7, features: @features}})
      {:ok, st} = Behavior.compute(c.env, s, today: c.today)
      assert %{model_version: 1, users: 4, last_mode: "full", last_error: nil} = st

      raw = reference_raw()
      {z, mu, sd} = zscores(raw)
      m = Behavior.current_model(s.id, c.env)
      assert m.users == 4
      close!(m.stats["mu"], mu, "mu")
      close!(m.stats["sigma"], sd, "sigma")
      assert m.stats["dim_names"] == Definition.names(s.definition)

      vs = vectors!(c, s)
      assert Map.keys(vs) |> Enum.sort() == Enum.sort(for u <- 1..4, do: usr(u))

      for u <- 1..4 do
        v = vs[usr(u)]
        assert v.model_version == 1 and v.cluster == 0
        assert v.window_end == Date.add(c.today, 1)
        close!(v.vec, z[u], "user #{u}")
      end

      # the user Op: dims, top |z| and the merged id resolving to the canonical user
      assert {:ok, %{vectors: [g]}} =
               Ops.run("behavior.vector_get", c.admin, %{env_id: c.env, user_id: usr(7)})

      assert g.space_key == "core" and g.current and g.dims == Definition.names(s.definition)
      close!(g.vec, z[1], "vector_get")
      [top | _] = g.top
      assert_in_delta abs(top.value), Enum.max(Enum.map(z[1], &abs/1)), 1.0e-3
      assert length(g.top) == 8

      assert {:ok, %{vectors: []}} =
               Ops.run("behavior.vector_get", c.admin, %{env_id: c.env, user_id: usr(5)})

      assert {:ok,
              %{state: %{model_version: 1, users: 4}, model: %{model_version: 1}, vectors: 4}} =
               Ops.run("behavior_spaces.status", c.admin, %{env_id: c.env, id: "core"})

      assert {:ok, %{vectors: [_, _], next: next}} =
               Ops.run("behavior_spaces.vectors", c.admin, %{env_id: c.env, id: "core", limit: 2})

      assert {:ok, %{vectors: [_, _]}} =
               Ops.run("behavior_spaces.vectors", c.admin, %{
                 env_id: c.env,
                 id: "core",
                 after: next
               })

      # incremental: U2 views again today; only U2 is rescored, with the frozen mu/sigma
      F.events(c.fx, [{"e20", 2, "view", "#{c.today} 00:00:01", env: c.envu}])
      since = DateTime.new!(c.today, ~T[00:00:00]) |> DateTime.to_unix(:millisecond)

      {:ok, st} = Behavior.compute(c.env, s, mode: :incremental, today: c.today, since: since)
      assert %{incremental_users: 1, last_mode: "incremental", model_version: 1} = st

      # one more view (per day) and one more active day
      r2 = raw[2] |> List.replace_at(1, 2 / 7) |> List.replace_at(9, 2.0)

      want =
        Enum.zip_with([Enum.map(r2, &slog/1), mu, sd], fn [f, a, b] -> (f - a) / b end)

      vs = vectors!(c, s)
      close!(vs[usr(2)].vec, want, "incremental user 2")
      close!(vs[usr(1)].vec, z[1], "user 1 unchanged")

      # a full run keeps the model (frozen); new_model fits version 2
      {:ok, %{model_version: 1}} = Behavior.compute(c.env, s, today: c.today)
      {:ok, %{model_version: 2}} = Behavior.compute(c.env, s, today: c.today, new_model: true)

      assert {:ok, %{models: [%{model_version: 2}, %{model_version: 1}], next: nil}} =
               Ops.run("behavior_spaces.models", c.admin, %{env_id: c.env, id: "core"})

      # a definition change makes the next full run fit a new model
      {:ok, _} =
        Behavior.update(c.prj.id, "core", %{
          definition: %{window_days: 7, features: Enum.take(@features, 2)}
        })

      {:ok, %{model_version: 3}} = Behavior.compute(c.env, s.id, today: c.today)

      assert %{"dim_names" => ["evt:purchase", "evt:view"]} =
               Behavior.current_model(s.id, c.env).stats

      # delete purges the vectors
      {:ok, _} = Behavior.delete(c.prj.id, "core")
      {:ok, :deleted} = Behavior.compute(c.env, s.id, today: c.today)
      assert Behavior.state(c.env, s.id) == nil
      assert vectors!(c, s) == %{}
    end

    test "PCA and clusters: vectors are the projection of the reference onto the stored model",
         c do
      s =
        create!(c, %{
          key: "pca",
          definition: %{
            window_days: 7,
            features: @features,
            reduce: %{kind: "pca", dims: 3},
            clusters: 2,
            sample: 1000
          }
        })

      {:ok, %{model_version: 1, users: 4}} = Behavior.compute(c.env, s, today: c.today)
      %Model{stats: st} = Behavior.current_model(s.id, c.env)
      assert st["dim_names"] == ["pc1", "pc2", "pc3"] and st["sample_users"] == 4
      %{"mean" => mean, "components" => comps, "explained" => explained} = st["pca"]
      assert length(comps) == 3 and Enum.all?(comps, &(length(&1) == 14))

      for row <- comps,
          do: assert(abs(:math.sqrt(Enum.sum(Enum.map(row, &(&1 * &1)))) - 1) < 1.0e-3)

      assert Enum.sum(explained) <= 1.0 + 1.0e-6
      %{"k" => 2, "centroids" => cents, "sizes" => sizes} = st["clusters"]
      assert Enum.sum(sizes) == 4

      {z, _, _} = zscores(reference_raw())
      vs = vectors!(c, s)

      for u <- 1..4 do
        y =
          for row <- comps,
              do: Enum.sum(Enum.zip_with([z[u], mean, row], fn [v, a, w] -> (v - a) * w end))

        close!(vs[usr(u)].vec, y, "pca user #{u}")

        d = Enum.map(cents, fn cc -> Enum.sum(Enum.zip_with(y, cc, &((&1 - &2) ** 2))) end)
        assert vs[usr(u)].cluster == Enum.find_index(d, &(&1 == Enum.min(d))) + 1
      end
    end

    test "tfidf_l2 rows are unit length tf-idf; log1p has no statistics", c do
      s =
        create!(c, %{
          key: "tfidf",
          definition: %{window_days: 7, features: Enum.take(@features, 3), transform: "tfidf_l2"}
        })

      {:ok, _} = Behavior.compute(c.env, s, today: c.today)
      raw = Map.new(reference_raw(), fn {u, r} -> {u, Enum.take(r, 5)} end)
      n = 4

      idf =
        for k <- 0..4,
            do: :math.log((1 + n) / (1 + Enum.count(raw, fn {_, r} -> Enum.at(r, k) > 0 end))) + 1

      vs = vectors!(c, s)

      for u <- 1..4 do
        x = Enum.zip_with(raw[u], idf, &(&1 * &2))
        norm = :math.sqrt(Enum.sum(Enum.map(x, &(&1 * &1))))
        close!(vs[usr(u)].vec, Enum.map(x, &(&1 / norm)), "tfidf user #{u}")
      end

      close!(Behavior.current_model(s.id, c.env).stats["idf"], idf, "idf")

      l =
        create!(c, %{
          key: "log",
          definition: %{window_days: 7, features: Enum.take(@features, 2), transform: "log1p"}
        })

      {:ok, _} = Behavior.compute(c.env, l, today: c.today)
      vs = vectors!(c, l)
      close!(vs[usr(1)].vec, [slog(2 / 7), slog(4 / 7)], "log1p user 1")
    end

    test "an empty window makes no model; incremental without a model does nothing", c do
      s =
        create!(c, %{
          key: "none",
          definition: %{features: [%{kind: "event_rate", event: "x"}], min_events: 1000}
        })

      assert {:ok, %{model_version: 0, users: 0}} = Behavior.compute(c.env, s, today: c.today)
      assert Behavior.current_model(s.id, c.env) == nil
      assert {:ok, :skipped} = Behavior.compute(c.env, s, mode: :incremental, today: c.today)
    end

    test "a full run drops older rows; an empty window keeps the model version and purges", c do
      s =
        create!(c, %{
          key: "drop",
          definition: %{window_days: 7, features: Enum.take(@features, 2)}
        })

      {:ok, %{model_version: 1}} = Behavior.compute(c.env, s, today: c.today)

      # a row the next full run does not rewrite (a merged id or a user who left the window)
      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.user_behavior_vectors
        (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
      VALUES (toUUID('#{c.envu}'), toUUID('#{uuid(s.id, "bsp")}'), 1, '#{c.today}',
        toUUID('#{F.uuid(9)}'), [0.5, 0.5], 0, 1)
      """)

      assert Map.has_key?(vectors!(c, s), usr(9))
      {:ok, %{model_version: 1, users: 4}} = Behavior.compute(c.env, s, today: c.today)
      vs = vectors!(c, s)
      refute Map.has_key?(vs, usr(9))
      assert map_size(vs) == 4

      # a refit over an empty window: no new model, the state keeps v1, the stale vectors go
      later = Date.add(c.today, 60)

      assert {:ok, %{model_version: 1, users: 0}} =
               Behavior.compute(c.env, s, today: later, new_model: true)

      assert Behavior.current_model(s.id, c.env).model_version == 1
      assert vectors!(c, s) == %{}
    end

    test "overflowing end-user values stay finite: the fit and the vectors succeed", c do
      F.events(c.fx, [
        {"e30", 6, "purchase", ts(c, 1), env: c.envu, props: %{"revenue" => 1.7e308}},
        {"e31", 6, "purchase", ts(c, 2), env: c.envu, props: %{"revenue" => 1.7e308}}
      ])

      for {key, extra} <- [
            {"big", %{reduce: %{kind: "pca", dims: 2}, clusters: 2}},
            {"bigt", %{transform: "tfidf_l2"}}
          ] do
        s =
          create!(c, %{
            key: key,
            definition: Map.merge(%{window_days: 7, features: Enum.take(@features, 4)}, extra)
          })

        assert {:ok, %{users: 5, last_error: nil}} = Behavior.compute(c.env, s, today: c.today)
        vs = vectors!(c, s)
        assert map_size(vs) == 5
        for {_, v} <- vs, x <- v.vec, do: assert(is_float(x) and abs(x) < 1.0e30)
      end
    end

    test "an incremental scores with the state's model, not a newer one whose write failed", c do
      s =
        create!(c, %{key: "inc", definition: %{window_days: 7, features: Enum.take(@features, 2)}})

      {:ok, %{model_version: 1}} = Behavior.compute(c.env, s, today: c.today)
      m = Behavior.current_model(s.id, c.env)

      Repo.insert!(%Model{
        space_id: s.id,
        env_id: c.env,
        model_version: 2,
        stats: m.stats,
        users: m.users,
        computed_at: m.computed_at
      })

      F.events(c.fx, [{"e20", 2, "view", "#{c.today} 00:00:01", env: c.envu}])
      since = DateTime.new!(c.today, ~T[00:00:00]) |> DateTime.to_unix(:millisecond)
      {:ok, st} = Behavior.compute(c.env, s, mode: :incremental, today: c.today, since: since)
      assert %{incremental_users: 1, model_version: 1} = st
      assert %{model_version: 1} = vectors!(c, s)[usr(2)]
    end

    test "a full run replaces rows written with a later clock", c do
      s =
        create!(c, %{key: "clk", definition: %{window_days: 7, features: Enum.take(@features, 2)}})

      ahead = System.os_time(:microsecond) + 3_600_000_000

      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.user_behavior_vectors
        (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
      VALUES (toUUID('#{c.envu}'), toUUID('#{uuid(s.id, "bsp")}'), 1, '#{c.today}',
        toUUID('#{F.uuid(1)}'), [9.0, 9.0], 0, #{ahead})
      """)

      {:ok, %{model_version: 1}} = Behavior.compute(c.env, s, today: c.today)
      refute vectors!(c, s)[usr(1)].vec == [9.0, 9.0]
    end

    test "a busy space returns without waiting; the job drops an incremental and snoozes a full",
         c do
      s =
        create!(c, %{
          key: "busy",
          definition: %{window_days: 7, features: Enum.take(@features, 2)}
        })

      me = self()

      holder =
        spawn_link(fn ->
          true = :global.set_lock({{Behavior, c.env, s.id}, self()})
          send(me, :locked)
          receive do: (:release -> :ok)
        end)

      assert_receive :locked
      assert {:ok, :busy} = Behavior.compute(c.env, s, today: c.today)
      args = %{"env_id" => c.env, "space_id" => s.id, "new_model" => false}
      assert :ok = Job.perform(%Oban.Job{args: Map.put(args, "mode", "incremental")})
      assert {:snooze, 60} = Job.perform(%Oban.Job{args: Map.put(args, "mode", "full")})
      assert Behavior.state(c.env, s.id) == nil
      send(holder, :release)
    end

    test "a run job records its state", c do
      s =
        create!(c, %{key: "job", definition: %{window_days: 7, features: Enum.take(@features, 2)}})

      assert :ok =
               Job.perform(%Oban.Job{
                 args: %{
                   "env_id" => c.env,
                   "space_id" => s.id,
                   "mode" => "full",
                   "new_model" => false
                 }
               })

      assert %{model_version: 1, users: 4} = Behavior.state(c.env, s.id)
    end
  end
end
