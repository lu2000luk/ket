defmodule Ket.Users.UnmergeTest do
  # `users.unmerge` end to end on ClickHouse: merge, squash, unmerge, and the events come back apart.
  # ClickHouse only: it drives the ClickHouse store below Ket.Analytics; the DuckDB store is #195's (its own tests)
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Insights.Cache
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Users.{Conn, Identity, Unmerge}
  alias Ket.Users.Jobs.Squash

  setup do
    fx = F.setup_db()
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    Application.put_env(:ket, Ket.Users, ch: ch)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Users)
      F.drop(fx)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    dev = Repo.insert!(%Member{email: "d@b.c"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: dev.id, role: "developer"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
    actor = &%Actor{kind: :member, id: &1.id, org_id: org.id, request_id: "r"}

    {:ok, e} = Conn.uuid(env.id, "env")
    anon = Ket.ID.derive_user(env.id, :anonymous, "anon-1")
    app = Ket.ID.derive_user(env.id, :app_user, "app-1")
    {:ok, a} = Conn.uuid(anon, "usr")
    {:ok, u} = Conn.uuid(app, "usr")

    # anon-1 browsed, then logged in as app-1 (the identify override a → u)
    Ch.query!(fx.w, """
    INSERT INTO #{fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, anonymous_id, app_user_id, retention_days, received_at)
    SELECT toUUID('#{e}'), toDateTime64('2026-08-0' || toString(number + 1), 3, 'UTC'), 'view', generateUUIDv4(number),
      if(number < 3, 'anon-1', 'app-1'), if(number < 3, toUUID('#{a}'), toUUID('#{u}')), 'anon-1',
      if(number < 3, '', 'app-1'), 365, now64(3)
    FROM numbers(5)
    """)

    Ch.query!(fx.w, """
    INSERT INTO #{fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at)
    VALUES ('#{e}', '#{a}', '#{u}', 'anon-1', 'identify', 1, now64(3) - INTERVAL 2 HOUR)
    """)

    Ch.query!(fx.w, "SYSTEM RELOAD DICTIONARY #{fx.db}.user_overrides_dict")

    %{
      fx: fx,
      env: env,
      dev: actor.(dev),
      viewer: actor.(viewer),
      anon: anon,
      app: app,
      a: a,
      u: u,
      ch: [conn: fx.w, database: fx.db]
    }
  end

  defp users(c),
    do:
      Ch.query!(c.fx.w, """
      SELECT groupUniqArray(toString(user_id)), uniqExact(#{c.fx.canon}(user_id)) FROM #{c.fx.db}.events
      """).rows

  defp unmerge(c, actor, user),
    do: Ops.run("users.unmerge", actor, %{"env_id" => c.env.id, "user_id" => user}, c.ch)

  defp settle(c) do
    # the Op's mutation is async (mutations_sync = 0); the dictionary refreshes on its own within LIFETIME
    :idle = wait_idle(c)
    Ch.query!(c.fx.w, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")
  end

  defp wait_idle(c, tries \\ 100) do
    case Squash.status(Conn.ch(c.ch, nil)) do
      :busy when tries > 0 -> Process.sleep(50) && wait_idle(c, tries - 1)
      other -> other
    end
  end

  test "registered as a destructive users:write Op that agents must confirm" do
    assert {:ok, op} = Ops.fetch("users.unmerge")

    assert {op.permission, op.scope, op.risk, op.confirm} ==
             {"users:write", :environment, :destructive, :destructive}
  end

  test "after a squash, unmerge splits the user again and is idempotent", c do
    assert {:ok, %{statements: 1}} = Squash.run(c.ch ++ [poll_ms: 20])
    assert [[[u], 1]] = users(c)
    assert u == c.u

    assert {:ok, %{user_id: anon, merged_into: app, events_restored: true}} =
             unmerge(c, c.dev, c.anon)

    assert {anon, app} == {c.anon, c.app}
    settle(c)
    assert [[ids, 2]] = users(c)
    assert Enum.sort(ids) == Enum.sort([c.a, c.u])

    # retry-safe, and the squash leaves an unmerged id alone
    assert {:ok, _} = unmerge(c, c.dev, c.anon)
    settle(c)
    assert {:ok, %{statements: 0}} = Squash.run(c.ch ++ [poll_ms: 20])
    assert [[_, 2]] = users(c)

    assert [audit] = Repo.all(from a in Ket.Audit.Entry, where: a.op == "users.unmerge", limit: 1)
    assert audit.actor_id == c.dev.id
  end

  test "a resumed squash restores ids unmerged since the job started, not since its last attempt",
       c do
    at = DateTime.utc_now()
    assert {:ok, %{statements: 1}} = Squash.run(c.ch ++ [poll_ms: 20])
    assert {:ok, _} = unmerge(c, c.dev, c.anon)
    settle(c)

    # an attempt before a snooze: its mutation, from pairs found before the unmerge, lands after the restore
    {:ok, e} = Conn.uuid(c.env.id, "env")
    [[part]] = Ch.query!(c.fx.w, "SELECT DISTINCT _partition_id FROM #{c.fx.db}.events").rows
    Ch.query!(c.fx.w, Squash.statement(c.fx.db, part, [{e, c.a, c.u}]))
    settle(c)
    assert [[[_], _]] = users(c)

    # the resumed attempt (same job, same inserted_at) puts them back
    assert {:ok, %{statements: 0}} = Squash.run([at: at] ++ c.ch ++ [poll_ms: 20])
    settle(c)
    assert [[ids, 2]] = users(c)
    assert Enum.sort(ids) == Enum.sort([c.a, c.u])
  end

  test "unmerge tells the insight result cache: the tombstone and the event restore", c do
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Cache.topic())
    assert {:ok, %{statements: 1}} = Squash.run(c.ch ++ [poll_ms: 20])
    assert {:ok, %{events_restored: true}} = unmerge(c, c.dev, c.anon)

    {:ok, e} = Conn.uuid(c.env.id, "env")
    env_id = c.env.id
    assert_receive {:overrides_changed, ^env_id}
    assert_receive {:overrides_changed, ^e}
  end

  test "before a squash, unmerge only needs the tombstone, and canonical ids split at once", c do
    assert [[_, 1]] = users(c)
    # loads the merge into the hot map, which unmerge must invalidate
    assert {:ok, app} = Identity.canonical(c.env.id, c.anon)
    assert app == c.app
    assert {:ok, _} = unmerge(c, c.dev, c.anon)
    assert Identity.canonical(c.env.id, c.anon) == {:ok, c.anon}
    settle(c)
    assert [[_, 2]] = users(c)
  end

  # the user ids holding the events of `distinct_id`
  defp holders(c, distinct_id) do
    [[ids]] =
      Ch.query!(
        c.fx.w,
        "SELECT groupUniqArray(toString(user_id)) FROM #{c.fx.db}.events WHERE distinct_id = {d:String}",
        %{"d" => distinct_id}
      ).rows

    ids
  end

  defp app2(c) do
    {:ok, v} = Conn.uuid(Ket.ID.derive_user(c.env.id, :app_user, "app-2"), "usr")
    v
  end

  defp override!(c, from, to, did, reason, version, created \\ "now64(3)", deleted \\ 0) do
    {:ok, e} = Conn.uuid(c.env.id, "env")

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at, is_deleted)
    VALUES ('#{e}', '#{from}', '#{to}', '#{did}', '#{reason}', #{version}, #{created}, #{deleted})
    """)
  end

  test "after the merge target moved (chain_flatten), unmerge still restores the id's squashed events",
       c do
    {:ok, %{statements: 1}} = Squash.run(c.ch ++ [poll_ms: 20])
    assert holders(c, "anon-1") == [c.u]

    # app-1 was then merged into app-2: anon-1's override now points at app-2, its rows still sit on app-1
    override!(c, c.a, app2(c), "anon-1", "chain_flatten", 3)

    assert {:ok, %{events_restored: true, merged_into: into}} = unmerge(c, c.dev, c.anon)
    assert into == Ket.ID.derive_user(c.env.id, :app_user, "app-2")
    settle(c)
    assert holders(c, "anon-1") == [c.a]
  end

  test "unmerge of a users.merge id (no distinct id on the override) finds it in the events", c do
    override!(c, c.u, app2(c), "", "merge", 1, "now64(3) - INTERVAL 2 HOUR")
    {:ok, _} = Squash.run(c.ch ++ [poll_ms: 20])
    assert holders(c, "app-1") == [app2(c)]

    assert {:ok, %{events_restored: true}} = unmerge(c, c.dev, c.app)
    settle(c)
    assert holders(c, "app-1") == [c.u]
  end

  test "a squash restores ids unmerged while it ran (its mutation may have passed their restore)",
       c do
    {:ok, %{statements: 1}} = Squash.run(c.ch ++ [poll_ms: 20])
    ch = Conn.ch(c.ch, nil)
    [[t0]] = Ch.query!(c.fx.w, "SELECT toUnixTimestamp64Milli(now64(3))").rows
    # the unmerge's own restore found nothing to move: the squash had not rewritten the rows yet
    override!(c, c.a, c.u, "anon-1", "identify", 10, "now64(3)", 1)

    assert Unmerge.restore_since(ch, t0) == 1
    settle(c)
    assert holders(c, "anon-1") == [c.a]
    assert Unmerge.restore_since(ch, t0 + 60_000) == 0
  end

  test "not merged, wrong id, no permission, agent without confirmation", c do
    assert {:error, %Error{code: :not_found}} = unmerge(c, c.dev, c.app)
    assert {:error, %Error{code: :invalid_id}} = unmerge(c, c.dev, c.env.id)
    assert {:error, %Error{code: :forbidden}} = unmerge(c, c.viewer, c.anon)

    agent = %{c.dev | kind: :agent, on_behalf_of: c.dev.id, id: "agt"}
    assert {:error, %Error{code: :confirmation_required}} = unmerge(c, agent, c.anon)
    assert [[_, 1]] = users(c)
  end
end
