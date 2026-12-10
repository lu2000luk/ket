defmodule Ket.Ops.InsightsFrameTest do
  # `insights.frame` (12 §7.1, roadmap #239): the body Grafana's Infinity data source sends (fixture) against real
  # ClickHouse, read back the way Infinity's backend parser reads it (root selector + typed columns); the frame
  # shaping of render-worker tables; Grafana's range and interval variables. Node-global boot config: not async.
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Analytics.CH.Editor, as: Users
  alias Ket.Ops.Insights.Frame
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @fixtures Path.expand("../../fixtures/grafana", __DIR__)

  setup_all do
    fx = F.setup_db()
    {:ok, r} = Ch.start_link(F.conn())
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot,
        ch_url: "http://ket:ket@#{@host}:18123/#{fx.db}",
        secret_key_base: String.duplicate("k", 64)
      )
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx, r: r}
  end

  setup %{fx: fx, r: r} do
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
    {:ok, uuid} = Ecto.UUID.load(bin)

    F.events(fx, [
      {"x1", 1, "signup", "2026-03-01 10:00:00", env: uuid},
      {"x2", 2, "signup", "2026-03-01 11:00:00", env: uuid},
      {"x3", 2, "view", "2026-03-02 12:00:00", env: uuid},
      # outside Grafana's range: not counted
      {"x4", 3, "view", "2026-03-05 12:00:00", env: uuid}
    ])

    on_exit(fn ->
      {:ok, c} = Ch.start_link(F.conn())
      Users.drop(uuid, database: fx.db, conn: c)
    end)

    member = Repo.insert!(%Member{email: "m@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: member.id, role: "project_admin"})

    %{
      env: env,
      member: %Actor{kind: :member, id: member.id, org_id: org.id, request_id: "req-1"},
      o: [conn: r, admin_conn: fx.w]
    }
  end

  defp frame(c, input),
    do: Ops.run("insights.frame", c.member, Map.put(input, "env_id", c.env.id), c.o)

  test "registered for Grafana: insights:read, env scope, POST route, PII masked" do
    assert {:ok, op} = Ops.fetch("insights.frame")

    assert {op.permission, op.scope, op.risk, op.http, op.pii_output} ==
             {"insights:read", :environment, :read,
              {:post, "/api/v1/environments/:env_id/insights/frame"}, true}
  end

  test "the Infinity request fixture: Grafana's range applies and Infinity's backend parser reads the frame",
       c do
    body = @fixtures |> Path.join("infinity-query.json") |> File.read!() |> Jason.decode!()
    assert {:ok, out} = frame(c, body)

    assert out.fields == [%{name: "event", type: "string"}, %{name: "n", type: "number"}]
    assert out.rows == [["signup", 2], ["view", 1]]
    assert out.meta.rows == 2
    refute out.meta.truncated

    # what Infinity does with `root_selector: "records"` and typed columns, on the JSON it receives
    json = out |> Jason.encode!() |> Jason.decode!()

    parsed =
      for rec <- json["records"],
          do: {rec["event"], rec["n"]}

    assert parsed == [{"signup", 2}, {"view", 1}]
    # and with `root_selector: "rows"` and index selectors over the typed fields
    assert Enum.map(json["fields"], & &1["type"]) == ["string", "number"]
    assert Enum.map(json["rows"], &Enum.at(&1, 1)) == [2, 1]
  end

  test "variables override Grafana's range; one query source; bad instants are refused", c do
    q =
      "SELECT count() AS n FROM events WHERE timestamp >= {date_from} AND timestamp < {date_to}"

    assert {:ok, %{rows: [[4]]}} =
             frame(c, %{
               "ketql" => q,
               "from" => "2026-03-01",
               "to" => 1_772_323_200_000,
               "variables" => %{"date_to" => "2026-03-31"}
             })

    assert {:error, %Error{code: :invalid_input}} =
             frame(c, %{"ketql" => q, "sql" => %{"query" => q}})

    assert {:error, %Error{code: :invalid_input, message: "from: epoch milliseconds or ISO 8601"}} =
             frame(c, %{"ketql" => q, "from" => "yesterday"})

    assert {:error, %Error{code: :invalid_input}} = frame(c, %{})
  end

  test "a shaped table becomes a frame: epoch ms times, typed fields, records" do
    cols = [
      %{"name" => "Date", "type" => "time"},
      %{"name" => "Plan", "type" => "text"},
      %{"name" => "view", "type" => "number"}
    ]

    rows = [[1_772_323_200, "pro", 120], [1_772_409_600.5, nil, 132]]

    assert Frame.frame(cols, rows, false, true, "UTC") == %{
             fields: [
               %{name: "Date", type: "time"},
               %{name: "Plan", type: "string"},
               %{name: "view", type: "number"}
             ],
             rows: [[1_772_323_200_000, "pro", 120], [1_772_409_600_500, nil, 132]],
             records: [
               %{"Date" => 1_772_323_200_000, "Plan" => "pro", "view" => 120},
               %{"Date" => 1_772_409_600_500, "Plan" => nil, "view" => 132}
             ],
             meta: %{rows: 2, truncated: false, timezone: "UTC"}
           }

    refute Map.has_key?(Frame.frame(cols, [], true, nil, nil), :records)
  end
end
