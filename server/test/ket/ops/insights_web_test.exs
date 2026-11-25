defmodule Ket.Ops.InsightsWebTest do
  # `insights.web` end to end: Op registry, authz, cast, and a run on a fresh ClickHouse database.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    {:ok, bin} = Ket.ID.decode(env.id, "env")
    {:ok, env_uuid} = Ecto.UUID.load(bin)

    F.events(fx, [
      {"v1", 1, "$pageview", "2026-03-01 10:00:00", env: env_uuid},
      {"v2", 2, "$pageview", "2026-03-01 11:00:00", env: env_uuid},
      {"v3", 1, "$pageview", "2026-03-01 12:00:00", env: env_uuid}
    ])

    member = Repo.insert!(%Member{email: "m@b.c"})
    nobody = Repo.insert!(%Member{email: "n@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: member.id, role: "viewer"})

    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"} end
    %{env: env, member: actor.(member), nobody: actor.(nobody), fx: fx}
  end

  defp web(c, actor, params \\ %{}) do
    query =
      Map.merge(
        %{"env_id" => c.env.id, "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-01"}},
        params
      )

    Ops.run("insights.web", actor, query, conn: c.fx.r, canon_fn: c.fx.canon)
  end

  test "registered with the plan's permission, scope and risk" do
    assert {:ok, op} = Ops.fetch("insights.web")
    assert {op.permission, op.scope, op.risk} == {"insights:read", :environment, :read}
  end

  test "an authorized member gets the tiles", c do
    assert {:ok, %{kind: "web", overview: o, tables: %{pages: [page]}}} = web(c, c.member)
    assert {o.visitors, o.pageviews, o.sessions} == {2, 3, 0}
    assert page.pageviews == 3
  end

  test "refresh skips the cache; cache metadata like insights.query", c do
    assert {:ok, %{meta: %{cached: false}}} = web(c, c.member)
    assert {:ok, %{meta: %{cached: true, computed_at: %DateTime{}}}} = web(c, c.member)
    assert {:ok, %{meta: %{cached: false}}} = web(c, c.member, %{"refresh" => true})
  end

  test "insights.web_live and insights.release_adoption: registry, authz, a run", c do
    for name <- ~w(insights.web_live insights.release_adoption) do
      assert {:ok, op} = Ops.fetch(name)
      assert {op.permission, op.scope, op.risk} == {"insights:read", :environment, :read}
    end

    live = %{"env_id" => c.env.id, "minutes" => 60}
    opts = [conn: c.fx.r, canon_fn: c.fx.canon]
    assert {:error, %Error{code: :forbidden}} = Ops.run("insights.web_live", c.nobody, live, opts)
    # the fixture's pageviews are months old
    assert {:ok, %{visitors: 0, minutes: 60}} = Ops.run("insights.web_live", c.member, live, opts)

    q = %{"env_id" => c.env.id, "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-01"}}

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("insights.release_adoption", c.nobody, q, opts)

    assert {:ok, %{kind: "release_adoption", versions: [], buckets: []}} =
             Ops.run("insights.release_adoption", c.member, q, opts)
  end

  test "missing permission is forbidden; bad input is invalid_input", c do
    assert {:error, %Error{code: :forbidden}} = web(c, c.nobody)
    assert {:error, %Error{code: :invalid_input}} = web(c, c.member, %{"limit" => 0})
  end
end
