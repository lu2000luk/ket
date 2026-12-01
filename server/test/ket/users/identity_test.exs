defmodule Ket.Users.IdentityTest do
  # The application's `state` role (Ket.Shard over the app DB) plus a fresh ClickHouse database migrated with the
  # real migrations; every test uses its own env, so the node-wide hot map never leaks between tests.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Shard, Tenancy, UserKV}
  alias Ket.Ingest.FanOut
  alias Ket.Insights.Cache
  alias Ket.QueryFixture
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Users.{Identity, Unmerge}
  alias Ket.Users.Identity.Hot
  alias Ket.Users.Jobs.Reconcile

  @system %Actor{kind: :system, id: "system"}

  setup_all do
    fx = QueryFixture.setup_db()

    ch = QueryFixture.db_conn(fx)

    Application.put_env(:ket, Ket.Users, ch: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Users)
      QueryFixture.drop(fx)
    end)

    %{fx: fx, ch: ch}
  end

  setup do
    on_exit(&Shard.flush/0)
    %{env: Ket.ID.generate("env")}
  end

  defp ev(name, anon, app, props \\ %{}),
    do:
      {name, 0, anon, app, nil, nil, 0, <<0::128>>, Jason.encode!(props), nil, nil, [], [], false}

  defp identify(anon, app), do: ev("$identify", anon, app)
  defp verified(ev), do: put_elem(ev, 13, true)
  defp alias_ev(anon, new, prev), do: ev("$create_alias", anon, new, %{"$previous_id" => prev})

  defp a(env, id), do: Ket.ID.derive_user(env, :anonymous, id)
  defp u(env, id), do: Ket.ID.derive_user(env, :app_user, id)

  defp pk(env, events), do: Identity.process(env, events, %{key_kind: :pk})
  defp sk(env, events), do: Identity.process(env, events, %{key_kind: :sk})

  defp canon(env, id) do
    {:ok, c} = Identity.canonical(env, id)
    c
  end

  defp uuid(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    Ecto.UUID.cast!(bin)
  end

  defp bin(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    bin
  end

  # an override decided elsewhere (another node, a caller that died before its state merge): only in ClickHouse
  defp override!(c, env, from, to) do
    QueryFixture.db_exec!(c.fx, c.ch, """
    INSERT INTO user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at)
    VALUES ('#{uuid(env)}', '#{uuid(from)}', '#{uuid(to)}', '', 'merge', #{System.os_time(:microsecond)}, now64(3))
    """)
  end

  defp event!(c, env, anon, app, received_ms, verified \\ 0) do
    QueryFixture.db_exec!(c.fx, c.ch, """
    INSERT INTO events (env_id, ts, event, uuid, distinct_id, anonymous_id, app_user_id, properties, received_at, retention_days, identity_verified)
    VALUES ('#{uuid(env)}', now64(3), '$identify', generateUUIDv4(), '#{anon}', '#{anon}', '#{app}', '{}', fromUnixTimestamp64Milli(#{received_ms}), 365, #{verified})
    """)
  end

  # every row of `from` in ClickHouse: [{to, reason, version}]
  defp rows(c, env, from) do
    QueryFixture.db_exec!(
      c.fx,
      c.ch,
      "SELECT toString(to_user_id), toString(reason), version FROM user_id_overrides " <>
        "WHERE env_id = {e:UUID} AND from_user_id = {f:UUID} ORDER BY version",
      %{"e" => uuid(env), "f" => uuid(from)}
    ).rows
  end

  describe "identify" do
    test "maps the anonymous id to the user; re-processing writes nothing (at-least-once)", c do
      assert {:ok, [r]} = pk(c.env, [identify("anon1", "u1")])
      assert r == %{status: :merged, from: a(c.env, "anon1"), to: u(c.env, "u1"), verified: false}
      assert [[to, "identify", _]] = rows(c, c.env, a(c.env, "anon1"))
      assert to == uuid(u(c.env, "u1"))
      assert canon(c.env, a(c.env, "anon1")) == u(c.env, "u1")
      assert canon(c.env, u(c.env, "u1")) == u(c.env, "u1")

      assert {:ok, [%{status: :exists}]} = pk(c.env, [identify("anon1", "u1")])

      assert {:ok, [%{status: :exists}, %{status: :exists}]} =
               pk(c.env, [identify("anon1", "u1"), identify("anon1", "u1")])

      assert length(rows(c, c.env, a(c.env, "anon1"))) == 1
    end

    test "an anonymous id already mapped to another user is a conflict (no merge)", c do
      ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :identity, :conflict]])
      {:ok, [%{status: :merged}]} = pk(c.env, [identify("anon1", "u1")])

      assert {:ok, [%{status: :conflict, to: to}]} = pk(c.env, [identify("anon1", "u2")])
      assert to == u(c.env, "u1")
      assert_received {[:ket, :identity, :conflict], ^ref, %{count: 1}, _}
      assert canon(c.env, a(c.env, "anon1")) == u(c.env, "u1")
      assert length(rows(c, c.env, a(c.env, "anon1"))) == 1
    end

    test "ops of one batch apply in order, other events are ignored", c do
      assert {:ok, [%{status: :merged}, %{status: :conflict}]} =
               pk(c.env, [
                 ev("$pageview", "anon1", nil),
                 identify("anon1", "u1"),
                 identify("anon1", "u2"),
                 identify(nil, "u3")
               ])
    end

    test "a stored merge tells the insight result cache", c do
      :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Cache.topic())
      {:ok, %{status: :merged}} = Identity.merge(c.env, u(c.env, "u1"), u(c.env, "u2"))
      {:ok, bin} = Ket.ID.decode(c.env, "env")
      env = Ecto.UUID.load!(bin)
      assert_receive {:overrides_changed, ^env}
    end

    test "identifying into a user that was merged goes straight to the canonical user", c do
      {:ok, %{status: :merged}} = Identity.merge(c.env, u(c.env, "u1"), u(c.env, "u2"))
      assert {:ok, [%{status: :merged, to: to}]} = pk(c.env, [identify("anon2", "u1")])
      assert to == u(c.env, "u2")
      assert {:ok, [%{status: :exists}]} = pk(c.env, [identify("anon2", "u2")])
    end

    test "concurrent identifies of one anonymous id serialize on its partition: one wins", c do
      results =
        1..20
        |> Task.async_stream(fn i -> pk(c.env, [identify("shared", "u#{i}")]) end,
          max_concurrency: 20
        )
        |> Enum.map(fn {:ok, {:ok, [r]}} -> r.status end)

      assert Enum.frequencies(results) == %{merged: 1, conflict: 19}
      assert [[_, "identify", _]] = rows(c, c.env, a(c.env, "shared"))
    end
  end

  describe "alias and merge" do
    test "a public-key alias merges only its own anonymous id (02 §8.2)", c do
      assert {:ok, [%{status: :merged, from: f1}]} = pk(c.env, [alias_ev("anon1", "u1", "anon1")])
      assert f1 == a(c.env, "anon1")
      assert [[_, "alias", _]] = rows(c, c.env, a(c.env, "anon1"))

      # any other previous id could be a victim's anonymous id: pre-claiming it must not work
      assert {:ok, []} = pk(c.env, [alias_ev("anon9", "attacker", "victim-anon")])
      assert rows(c, c.env, a(c.env, "victim-anon")) == []
      assert {:ok, [%{status: :merged}]} = pk(c.env, [identify("victim-anon", "victim")])
    end

    test "a secret-key alias of two app users merges them and flattens what pointed at the old one",
         c do
      {:ok, _} = pk(c.env, [identify("anon1", "u1")])

      assert {:ok, [%{status: :merged, from: f, to: t}]} =
               sk(c.env, [alias_ev("anon7", "u2", "u1")])

      assert {f, t} == {u(c.env, "u1"), u(c.env, "u2")}

      # the superseded identify row may already be merged away (ReplacingMergeTree)
      assert [to, "chain_flatten", _] = List.last(rows(c, c.env, a(c.env, "anon1")))
      assert to == uuid(u(c.env, "u2"))
      assert canon(c.env, a(c.env, "anon1")) == u(c.env, "u2")

      {:ok, ids} = Identity.merged_ids(c.env, u(c.env, "u2"))
      assert Enum.sort(ids) == Enum.sort([u(c.env, "u2"), u(c.env, "u1"), a(c.env, "anon1")])
    end

    test "chains collapse and a merge back is not a cycle", c do
      {:ok, _} = pk(c.env, [identify("anon1", "u1")])
      {:ok, %{status: :merged}} = Identity.merge(c.env, u(c.env, "u1"), u(c.env, "u2"))
      {:ok, %{status: :merged}} = Identity.merge(c.env, u(c.env, "u2"), u(c.env, "u3"))

      for id <- [a(c.env, "anon1"), u(c.env, "u1"), u(c.env, "u2")],
          do: assert(canon(c.env, id) == u(c.env, "u3"))

      # every from row points at the canonical user: one dictionary hop
      for id <- [a(c.env, "anon1"), u(c.env, "u1"), u(c.env, "u2")] do
        assert [to, _, _] = List.last(rows(c, c.env, id))
        assert to == uuid(u(c.env, "u3"))
      end

      assert {:ok, %{status: :exists}} = Identity.merge(c.env, u(c.env, "u3"), u(c.env, "u1"))
      assert {:ok, %{status: :exists}} = Identity.merge(c.env, u(c.env, "u1"), u(c.env, "u3"))
      assert canon(c.env, u(c.env, "u3")) == u(c.env, "u3")
    end

    test "concurrent opposite merges of two users serialize: one merges, no cycle", c do
      {u1, u2} = {u(c.env, "u1"), u(c.env, "u2")}

      statuses =
        [{u1, u2}, {u2, u1}]
        |> Task.async_stream(fn {f, t} -> Identity.merge(c.env, f, t) end, max_concurrency: 2)
        |> Enum.map(fn {:ok, {:ok, r}} -> r.status end)

      assert Enum.sort(statuses) == [:exists, :merged]
      assert canon(c.env, u1) == canon(c.env, u2)
      assert canon(c.env, u1) in [u1, u2]
    end

    test "an identify that decided on a stale view of its target is flattened onto the target's merge",
         c do
      {anon, u1, w} = {a(c.env, "anon1"), u(c.env, "u1"), u(c.env, "w")}
      {:ok, 2} = Shard.incr({c.env, anon}, "n", 2)
      # this node still caches "u1 has no override" while another node merged u1 -> w
      Hot.put_fetched(bin(c.env), bin(u1), nil, 0)
      override!(c, c.env, u1, w)

      assert {:ok, [%{status: :merged, to: ^u1}]} = pk(c.env, [verified(identify("anon1", "u1"))])

      # one dictionary hop: anon1's latest row points at w, and its state followed u1 into w
      assert [to, "chain_flatten", _] = List.last(rows(c, c.env, anon))
      assert to == uuid(w)
      assert Shard.count({c.env, w}, "n") == {:ok, 2}
      assert Shard.count({c.env, u1}, "n") == {:ok, 0}
    end

    test "invalid ids", c do
      assert {:error, %{code: :invalid_id}} = Identity.merge(c.env, "nope", u(c.env, "u1"))
      assert {:error, %{code: :invalid_id}} = Identity.canonical("env_x", u(c.env, "u1"))
    end
  end

  describe "verification" do
    test "unverified merges still happen and are reported; sk and verified events are verified",
         c do
      assert {:ok, [%{status: :merged, verified: false}]} = pk(c.env, [identify("a1", "u1")])
      assert {:ok, [%{verified: true}]} = sk(c.env, [identify("a2", "u2")])
      verified = put_elem(identify("a3", "u3"), 13, true)
      assert {:ok, [%{status: :merged, verified: true}]} = pk(c.env, [verified])
    end

    test "an unverified pk identify merges but moves no per-user state while the env requires verification",
         c do
      {anon, victim} = {a(c.env, "attacker"), u(c.env, "victim")}
      {:ok, 7} = Shard.incr({c.env, anon}, "n", 7)
      {:ok, _} = UserKV.set(@system, c.env, anon, "planted", "x")

      # an env Ket.Keys does not know requires verification (fail closed)
      assert {:ok, [%{status: :merged, verified: false}]} =
               pk(c.env, [identify("attacker", "victim")])

      assert canon(c.env, anon) == victim
      assert Shard.count({c.env, victim}, "n") == {:ok, 0}
      assert UserKV.list(c.env, victim) == {:ok, []}
      assert {:ok, [%{key: "planted"}]} = UserKV.list(c.env, anon)
    end
  end

  describe "per-user state" do
    test "counters, values and User Store keys move to the target; the target wins", c do
      {from, to} = {a(c.env, "anon1"), u(c.env, "u1")}
      {:ok, 2} = Shard.incr({c.env, from}, "n", 2)
      {:ok, 3} = Shard.incr({c.env, to}, "n", 3)
      {:ok, _} = UserKV.set(@system, c.env, from, "k1", "src")
      {:ok, _} = UserKV.set(@system, c.env, from, "both", "src")
      {:ok, _} = UserKV.set(@system, c.env, to, "both", "dst")

      {:ok, [%{status: :merged}]} = pk(c.env, [verified(identify("anon1", "u1"))])

      assert Shard.count({c.env, to}, "n") == {:ok, 5}
      assert {:ok, %{value: "src"}} = UserKV.get(c.env, to, "k1")
      assert {:ok, %{value: "dst"}} = UserKV.get(c.env, to, "both")
      assert UserKV.list(c.env, from) == {:ok, []}

      # a retried state merge with the same idem applies nothing twice
      assert :ok = UserKV.merge(c.env, from, to, idem: "x")
      assert :ok = UserKV.merge(c.env, from, to, idem: "x")
      assert Shard.count({c.env, to}, "n") == {:ok, 5}
    end
  end

  describe "ClickHouse" do
    test "ket_canon resolves the written overrides", c do
      {:ok, _} = pk(c.env, [identify("anon1", "u1")])
      {:ok, _} = Identity.merge(c.env, u(c.env, "u1"), u(c.env, "u2"))
      QueryFixture.db_exec!(c.fx, c.ch, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

      for {id, want} <- [
            {a(c.env, "anon1"), u(c.env, "u2")},
            {u(c.env, "u1"), u(c.env, "u2")},
            {u(c.env, "u2"), u(c.env, "u2")}
          ] do
        assert [[got]] =
                 QueryFixture.db_exec!(
                   c.fx,
                   c.ch,
                   "SELECT toString(#{c.fx.canon}(toUUID({u:String})))",
                   %{
                     "u" => uuid(id)
                   }
                 ).rows

        assert got == uuid(want)
      end
    end

    test "replay re-processes stored identity events and is idempotent", c do
      now = System.os_time(:millisecond)

      QueryFixture.db_exec!(c.fx, c.ch, """
      INSERT INTO events (env_id, ts, event, uuid, distinct_id, anonymous_id, app_user_id, properties, received_at, retention_days)
      VALUES
        ('#{uuid(c.env)}', now64(3), '$identify', generateUUIDv4(), 'r1', 'r1', 'ru1', '{}', fromUnixTimestamp64Milli(#{now}), 365),
        ('#{uuid(c.env)}', now64(3), '$create_alias', generateUUIDv4(), 'r2', 'r2', 'ru2', '{"$previous_id":"r2"}', fromUnixTimestamp64Milli(#{now}), 365),
        ('#{uuid(c.env)}', now64(3), '$create_alias', generateUUIDv4(), 'r3', 'r3', 'ru3', '{"$previous_id":"other"}', fromUnixTimestamp64Milli(#{now}), 365)
      """)

      assert {:ok, [%{status: :merged}, %{status: :merged}]} =
               Identity.replay(c.env, now - 1000, now + 1000)

      assert canon(c.env, a(c.env, "r1")) == u(c.env, "ru1")
      assert canon(c.env, a(c.env, "r2")) == u(c.env, "ru2")
      assert canon(c.env, a(c.env, "other")) == a(c.env, "other")

      assert {:ok, [%{status: :exists}, %{status: :exists}]} =
               Identity.replay(c.env, now - 1000, now + 1000)
    end

    test "replay redoes the state merge of a recent decision whose caller died after deciding",
         c do
      now = System.os_time(:millisecond)
      {anon, user} = {a(c.env, "d1"), u(c.env, "du1")}
      {:ok, 3} = Shard.incr({c.env, anon}, "n", 3)
      override!(c, c.env, anon, user)
      event!(c, c.env, "d1", "du1", now, 1)

      assert {:ok, [%{status: :exists}]} = Identity.replay(c.env, now - 1000, now + 1000)
      assert Shard.count({c.env, user}, "n") == {:ok, 3}
      # idempotent: nothing left to move
      assert {:ok, [%{status: :exists}]} = Identity.replay(c.env, now - 1000, now + 1000)
      assert Shard.count({c.env, user}, "n") == {:ok, 3}
    end

    # DuckDB: Ket.Users.Unmerge still writes through a read connection; #195 rewrites unmerge and drops this guard
    test "replay does not undo an unmerge made after the event was received", c do
      if c.backend != :duckdb, do: replay_after_unmerge(c)
    end
  end

  defp replay_after_unmerge(c) do
    now = System.os_time(:millisecond)
    event!(c, c.env, "x1", "xu1", now - 2000)
    {:ok, [%{status: :merged}]} = pk(c.env, [identify("x1", "xu1")])
    {:ok, _} = Unmerge.unmerge(c.env, a(c.env, "x1"), database: c.fx.db)

    assert {:ok, [%{status: :skipped}]} = Identity.replay(c.env, now - 5000, now)
    assert canon(c.env, a(c.env, "x1")) == a(c.env, "x1")
  end

  describe "reconcile job" do
    @slice 300_000

    test "slices tile from the previous completed run, stable whatever the job's insert jitter" do
      t = 1_800_000_000_000 - rem(1_800_000_000_000, @slice)
      {s1, u1} = Reconcile.slice(t + 1_234, nil)
      assert {s1, u1} == {t - 2 * @slice, t - @slice}
      # next run 5 min + 3 s later, after a missed run, and a duplicate in the same window
      assert Reconcile.slice(t + @slice + 3_000, t + 1_234) == {u1, t}
      assert Reconcile.slice(t + 3 * @slice + 9, t + 1_234) == {u1, t + 2 * @slice}
      {s, u} = Reconcile.slice(t + 2_000, t + 1_234)
      assert s == u and :ok == Reconcile.run(s, u)
    end

    test "a catch-up window is replayed one 5-minute slice at a time" do
      assert Reconcile.slices(0, 2 * @slice + 7) == [
               {0, @slice},
               {@slice, 2 * @slice},
               {2 * @slice, 2 * @slice + 7}
             ]

      assert Reconcile.slices(5, 5) == []
    end

    test "perform replays from the last completed run to the boundary 5 minutes back", c do
      now = System.os_time(:millisecond)
      edge = now - rem(now, @slice)
      event!(c, c.env, "j1", "ju1", now)

      prev = DateTime.from_unix!((edge - @slice + 10) * 1000, :microsecond)

      Repo.insert!(%{
        Ecto.Changeset.apply_changes(Reconcile.new(%{}))
        | state: "completed",
          inserted_at: prev,
          completed_at: prev
      })

      at =
        &%Oban.Job{id: -1, inserted_at: DateTime.from_unix!(edge + &1 * @slice + 5, :millisecond)}

      # this run's slice ends at `edge`: the event is not in it yet
      assert :ok = Reconcile.perform(at.(1))
      assert canon(c.env, a(c.env, "j1")) == a(c.env, "j1")
      Identity.invalidate(c.env, [a(c.env, "j1")])
      assert :ok = Reconcile.perform(at.(2))
      assert canon(c.env, a(c.env, "j1")) == u(c.env, "ju1")
    end
  end

  describe "fan-out and op" do
    setup c do
      {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
      {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: p.id,
          name: "Prod",
          slug: "prod",
          kind: "production"
        })

      admin = Repo.insert!(%Member{email: "a@b.c"})
      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: admin.id, role: "project_admin"})
      Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
      mk = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"} end
      Map.merge(c, %{op_env: env.id, admin: mk.(admin), viewer: mk.(viewer)})
    end

    test "the post-ack fan-out processes identity events", c do
      ctx = %{env_id: c.env, key_kind: :pk}
      assert FanOut.after_ack(ctx, [identify("anon1", "u1")]) == :ok
      assert canon(c.env, a(c.env, "anon1")) == u(c.env, "u1")
    end

    test "users.merge needs users:write", c do
      params = %{
        "env_id" => c.op_env,
        "from_user_id" => u(c.op_env, "x"),
        "to_user_id" => u(c.op_env, "y")
      }

      assert {:error, %{code: :forbidden}} = Ops.run("users.merge", c.viewer, params)

      assert {:error, %{code: :invalid_input}} =
               Ops.run("users.merge", c.admin, %{params | "to_user_id" => u(c.op_env, "x")})

      # the Postgres sandbox has one connection, held by the Op's transaction: load the partition's shard key first
      {:ok, %{status: :exists}} = Identity.merge(c.op_env, u(c.op_env, "x"), u(c.op_env, "x"))
      assert {:ok, %{status: "merged", to_user_id: to}} = Ops.run("users.merge", c.admin, params)
      assert to == u(c.op_env, "y")
      assert {:ok, %{status: "exists"}} = Ops.run("users.merge", c.admin, params)
      assert canon(c.op_env, u(c.op_env, "x")) == u(c.op_env, "y")
    end
  end
end
