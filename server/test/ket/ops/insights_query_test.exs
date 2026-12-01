defmodule Ket.Ops.InsightsQueryTest do
  # `insights.query` end to end: Op registry, authz, cast, and a trends run on a fresh ClickHouse database.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])
    # the Op reads the database name from the configured KET_CH_URL path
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

    # the environment's events live under its UUID (`env_...` decodes to it)
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    {:ok, env_uuid} = Ecto.UUID.load(bin)

    F.events(fx, [
      {"v1", 1, "view", "2026-03-01 10:00:00", env: env_uuid},
      {"v2", 2, "view", "2026-03-01 11:00:00", env: env_uuid},
      {"v3", 1, "view", "2026-03-01 12:00:00", env: env_uuid}
    ])

    member = Repo.insert!(%Member{email: "m@b.c"})
    nobody = Repo.insert!(%Member{email: "n@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: member.id, role: "viewer"})

    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"} end
    %{env: env, member: actor.(member), nobody: actor.(nobody), fx: fx}
  end

  defp trends(c, params \\ %{}) do
    query =
      Map.merge(
        %{
          "kind" => "trends",
          "date_range" => %{"from" => "2026-03-01", "to" => "2026-03-01", "timezone" => "UTC"},
          "interval" => "day",
          "series" => [%{"event" => "view", "math" => "total"}]
        },
        params
      )

    Ops.run("insights.query", c.member, Map.put(query, "env_id", c.env.id), conn: c.fx.r)
  end

  test "registered with the plan's permission, scope and risk" do
    assert {:ok, op} = Ops.fetch("insights.query")
    assert {op.permission, op.scope, op.risk} == {"insights:read", :environment, :read}
  end

  test "an authorized member gets the trends result", c do
    assert {:ok, %{kind: "trends", timezone: "UTC", series: [s]}} = trends(c)
    assert {s.event, s.math, s.total} == {"view", "total", 3}
    assert [%{value: 3}] = s.data
  end

  test "a repeated load hits the result cache; refresh recomputes and replaces it", c do
    {:ok, a} = trends(c)
    {:ok, b} = trends(c)
    assert {a.meta.cached, b.meta.cached} == {false, true}
    assert b.series == a.series and b.meta.computed_at == a.meta.computed_at

    {:ok, r} = trends(c, %{"refresh" => true})
    assert r.meta.cached == false
    {:ok, d} = trends(c)
    assert d.meta.cached and d.meta.computed_at == r.meta.computed_at
  end

  test "missing permission is forbidden", c do
    assert {:error, %Error{code: :forbidden}} =
             Ops.run(
               "insights.query",
               c.nobody,
               %{
                 "env_id" => c.env.id,
                 "kind" => "trends",
                 "date_range" => %{"from" => "-1d"},
                 "series" => [%{"event" => "view"}]
               },
               conn: c.fx.r
             )
  end

  test "an invalid AST is invalid_input with the schema errors", c do
    assert {:error, %Error{code: :invalid_input, details: %{errors: [_ | _]}}} =
             trends(c, %{"kind" => "bogus"})

    assert {:error, %Error{code: :invalid_input}} = trends(c, %{"series" => []})
  end

  test "an unknown environment is not_found", c do
    assert {:error, %Error{code: :not_found}} =
             Ops.run(
               "insights.query",
               c.member,
               %{
                 "env_id" => "env_01h455vb4pex5vsknk084sn02q",
                 "kind" => "trends",
                 "date_range" => %{"from" => "-1d"},
                 "series" => [%{"event" => "view"}]
               },
               conn: c.fx.r
             )
  end
end
