defmodule Ket.Ops.DashboardsGrafanaTest do
  # Ops dashboards.import_grafana_preview, import_grafana and export_grafana (26 §19, #560): the JSON or a URL (a fake
  # server behind Ket.Egress), skipped tiles, what an import saves and gives back, other projects' environments, and
  # every way a URL fails. App env (the egress exemption) is node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn

  alias Ket.{Error, Ops}
  alias Ket.Grafana.Import
  alias Ket.Insights.Dashboards
  alias Ket.Ops.Dashboards.ImportGrafana
  alias Ket.Test.ConnectorsFixture

  @node Path.expand("../../fixtures/grafana/import/node.json", __DIR__)

  def init(o), do: o

  def call(%{request_path: "/ok"} = conn, _), do: send_resp(conn, 200, File.read!(@node))
  def call(%{request_path: "/html"} = conn, _), do: send_resp(conn, 200, "<html>Sign in</html>")

  def call(%{request_path: "/login"} = conn, _),
    do: conn |> put_resp_header("location", "/login") |> send_resp(302, "")

  def call(%{request_path: "/big"} = conn, _),
    do: send_resp(conn, 200, ~s({"a":") <> String.duplicate("x", 3000) <> ~s("}))

  def call(conn, _), do: send_resp(conn, 404, "")

  setup do
    c = ConnectorsFixture.tenancy()
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
    Map.merge(c, %{boot: boot, json: @node |> File.read!() |> Jason.decode!()})
  end

  defp serve do
    {:ok, bandit} =
      Bandit.start_link(plug: __MODULE__, port: 0, ip: :loopback, startup_log: false)

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    Application.put_env(:ket, Import, allow_hosts: ["127.0.0.1"])
    on_exit(fn -> Application.delete_env(:ket, Import) end)
    "http://127.0.0.1:#{port}"
  end

  defp op(c, name, input),
    do:
      Ops.run(
        "dashboards." <> name,
        c.admin,
        %{"project_id" => c.project}
        |> Map.merge(if name =~ "grafana", do: %{"env_id" => c.env}, else: %{})
        |> Map.merge(input)
      )

  test "preview, import without a tile, export gives the original panels back", c do
    assert {:ok, p} = op(c, "import_grafana_preview", %{"json" => c.json})
    assert p.name == "Hosts"
    assert p.max_tiles == 50

    assert %{status: "unsupported", construct: "predict_linear", section: "Details"} =
             Enum.find(p.tiles, &(&1.key == "g8"))

    assert [%{key: "ds", mapping: "prometheus", panels: 7}] = p.datasources
    assert {:ok, %{dashboards: []}} = op(c, "list", %{})

    assert {:ok, d} =
             op(c, "import_grafana", %{"json" => c.json, "skip" => ["g3"], "name" => "My hosts"})

    assert d.name == "My hosts"
    assert length(d.tiles) == length(p.tiles) - 1
    refute Map.has_key?(d, :grafana)

    # the tiles are saved ones: they can be laid out and read back
    assert {:ok, row} = Dashboards.get(c.project, d.id)
    assert row.grafana == nil
    assert Dashboards.grafana(row)["title"] == "Hosts"

    assert {:ok, out} = op(c, "export_grafana", %{"id" => d.id})
    assert out.filename == "my-hosts.json"
    assert out.notes == []

    want =
      c.json["panels"] |> Enum.reject(&(&1["id"] == 3)) |> Enum.map(&Map.delete(&1, "gridPos"))

    assert out.dashboard["panels"]
           |> Enum.map(&Map.delete(&1, "gridPos"))
           |> Enum.map(fn p -> if p["type"] == "row", do: Map.delete(p, "panels"), else: p end) ==
             Enum.map(want, fn p ->
               if p["type"] == "row", do: Map.delete(p, "panels"), else: p
             end)

    assert {:ok, _} =
             op(c, "delete", %{"id" => d.id})
  end

  test "a Ket dashboard out and in again", c do
    {:ok, d} =
      op(c, "create", %{
        "name" => "Nodes",
        "tiles" => [
          %{
            "type" => "metric",
            "title" => "CPU",
            "config" => %{"signal" => "krm", "name" => "system.cpu.utilization"}
          }
        ]
      })

    assert {:ok, %{dashboard: json}} =
             op(c, "export_grafana", %{"id" => d.id, "datasource" => "provisioned"})

    assert [%{"targets" => [%{"datasource" => %{"uid" => "ket-prom-env_" <> _}}]}] =
             json["panels"]

    assert {:ok, again} = op(c, "import_grafana", %{"json" => json})
    assert again.tiles == d.tiles

    # an insight of another project stays as a note instead of failing the import
    tile = %{"id" => "x", "type" => "insight", "insight_id" => "ins_01h455vb4pex5vsknk084sn02q"}
    panel = json["panels"] |> hd() |> put_in(["ket", "tile"], tile)

    assert {:ok, %{tiles: [%{"type" => "text", "text" => text}]}} =
             op(c, "import_grafana", %{"json" => %{json | "panels" => [panel]}})

    assert text =~ "is not a saved insight"
  end

  test "a copy exports the original panels too; the copied tiles are what the caller asked for",
       c do
    {:ok, d} = op(c, "import_grafana", %{"json" => c.json})

    assert {:ok, copy} =
             op(c, "create", %{"name" => "Copy of Hosts", "from_dashboard_id" => d.id})

    assert copy.id != d.id
    assert {copy.tiles, copy.variables} == {d.tiles, d.variables}
    {:ok, a} = op(c, "export_grafana", %{"id" => d.id})
    {:ok, b} = op(c, "export_grafana", %{"id" => copy.id})
    assert b.dashboard == %{a.dashboard | "title" => "Copy of Hosts"}

    assert {:ok, %{tiles: [], description: "mine"}} =
             op(c, "create", %{
               "name" => "Empty",
               "description" => "mine",
               "tiles" => [],
               "from_dashboard_id" => d.id
             })

    assert {:error, %Error{code: :not_found}} =
             op(c, "create", %{
               "name" => "X",
               "from_dashboard_id" => "dsh_01h455vb4pex5vsknk084sn02q"
             })
  end

  test "the values are queried before the write transaction", c do
    input = %{
      json: c.json,
      url: nil,
      env_id: c.env,
      datasources: nil,
      skip: nil,
      name: nil,
      icon: nil,
      private: nil
    }

    {:ok, target} = Ops.resolve(:project, %{project_id: c.project})

    assert {:ok, opts} =
             ImportGrafana.prepare(c.admin, input, target: target)

    assert %{name: "Hosts", tiles: [_ | _]} = opts[:plan]
    # run/3 takes that plan: the JSON is not read again
    assert {:ok, %{name: "Hosts"}, _} =
             ImportGrafana.run(c.admin, %{input | json: nil}, opts)
  end

  test "an environment of another project, no input, both inputs", c do
    {:ok, other} = Ket.Tenancy.create_project(%{org_id: c.org, slug: "b", name: "B"})

    {:ok, env} =
      Ket.Tenancy.create_environment(%{
        project_id: other.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    for {name, input} <- [
          {"import_grafana_preview", %{"json" => c.json, "env_id" => env.id}},
          {"import_grafana_preview", %{}},
          {"import_grafana", %{"json" => c.json, "url" => "https://example.com"}}
        ],
        do: assert({:error, %Error{code: :invalid_input}} = op(c, name, input))
  end

  test "from a URL, and what each failure tells to do", c do
    base = serve()
    assert {:ok, %{name: "Hosts"}} = op(c, "import_grafana_preview", %{"url" => base <> "/ok"})
    assert {:ok, %{name: "Hosts"}} = op(c, "import_grafana", %{"url" => base <> "/ok"})

    Application.put_env(:ket, :boot, Keyword.put(c.boot, :grafana_import_max_kb, 2))

    for {path, says} <- [
          {"/html", "not dashboard JSON"},
          {"/login", "needs a sign-in"},
          {"/none", "HTTP 404"},
          {"/big", "KET_GRAFANA_IMPORT_MAX_KB"}
        ] do
      assert {:error, %Error{code: :invalid_input, message: m}} =
               op(c, "import_grafana_preview", %{"url" => base <> path})

      assert m =~ says
    end

    Application.delete_env(:ket, Import)

    assert {:error, %Error{message: m}} =
             op(c, "import_grafana_preview", %{"url" => base <> "/ok"})

    assert m =~ "does not connect to that address"
  end
end
