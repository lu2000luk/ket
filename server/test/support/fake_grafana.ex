defmodule Ket.Test.FakeGrafana do
  @moduledoc """
  The parts of the Grafana HTTP API `Ket.Grafana` uses (26 §17), Bandit on port 0, from Grafana's API docs:

    * folders: `GET /api/folders/:uid`, `POST /api/folders`
    * dashboards: `POST /api/dashboards/db` (each save bumps `version`), `GET|DELETE /api/dashboards/uid/:uid`
    * data sources: `GET /api/datasources/uid/:uid`, `POST /api/datasources`, `PUT /api/datasources/uid/:uid`
    * Grafana Live: `POST /api/live/push/:stream` (Influx line protocol, kept in `pushes/1`)

  Every call needs `Authorization: Bearer <token>` (`token/0`), else 401. `edit/3` changes a dashboard as a
  user in Grafana would (a new version); `fail/2` answers 500 to a path prefix; `log/1` lists `{method, path}`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @token "glsa_fake"

  def token, do: @token

  def start do
    {:ok, agent} =
      Agent.start(fn ->
        %{folders: %{}, dashboards: %{}, datasources: %{}, pushes: [], log: [], fails: []}
      end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  def state(%{agent: a}), do: Agent.get(a, & &1)
  def log(f), do: f |> state() |> Map.fetch!(:log) |> Enum.reverse()
  def pushes(f), do: f |> state() |> Map.fetch!(:pushes) |> Enum.reverse()
  def dashboard(f, uid), do: f |> state() |> get_in([:dashboards, uid])
  def fail(%{agent: a}, prefix), do: Agent.update(a, &%{&1 | fails: [prefix | &1.fails]})

  @doc "Edits dashboard `uid` in Grafana: `fun` changes its JSON, the version goes up by one."
  def edit(%{agent: a}, uid, fun),
    do:
      Agent.update(a, fn s ->
        update_in(s, [:dashboards, uid], fn d ->
          v = d.version + 1
          %{d | version: v, json: d.json |> fun.() |> Map.put("version", v)}
        end)
      end)

  def init(agent), do: agent

  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    Agent.update(agent, &%{&1 | log: [{conn.method, conn.request_path} | &1.log]})

    failing? =
      Agent.get(agent, fn s -> Enum.any?(s.fails, &String.starts_with?(conn.request_path, &1)) end)

    cond do
      get_req_header(conn, "authorization") != ["Bearer " <> @token] ->
        reply(conn, 401, %{"message" => "Unauthorized"})

      failing? ->
        reply(conn, 500, %{"message" => "internal error"})

      true ->
        route(conn, conn.method, conn.path_info, body, agent)
    end
  end

  defp route(conn, "GET", ["api", "folders", uid], _body, agent) do
    case Agent.get(agent, & &1.folders[uid]) do
      nil -> reply(conn, 404, %{"message" => "folder not found"})
      f -> reply(conn, 200, f)
    end
  end

  defp route(conn, "POST", ["api", "folders"], body, agent) do
    %{"uid" => uid, "title" => title} = Jason.decode!(body)
    f = %{"uid" => uid, "title" => title, "id" => 1}
    Agent.update(agent, &put_in(&1, [:folders, uid], f))
    reply(conn, 200, f)
  end

  defp route(conn, "POST", ["api", "dashboards", "db"], body, agent) do
    %{"dashboard" => json, "folderUid" => folder} = Jason.decode!(body)
    uid = json["uid"]

    # Grafana matches a save by title within the folder too: another uid with this title is a name clash
    clash? =
      Agent.get(agent, fn s ->
        Enum.any?(s.dashboards, fn {u, d} ->
          u != uid and d.folder == folder and d.json["title"] == json["title"]
        end)
      end)

    cond do
      clash? ->
        reply(conn, 412, %{
          "status" => "name-exists",
          "message" => "A dashboard with the same name in the folder already exists"
        })

      Agent.get(agent, &Map.has_key?(&1.folders, folder)) ->
        v =
          Agent.get_and_update(agent, fn s ->
            v = (get_in(s, [:dashboards, uid, :version]) || 0) + 1
            d = %{json: Map.put(json, "version", v), version: v, folder: folder}
            {v, put_in(s, [:dashboards, uid], d)}
          end)

        reply(conn, 200, %{
          "id" => 1,
          "uid" => uid,
          "url" => "/d/#{uid}/slug",
          "status" => "success",
          "version" => v
        })

      true ->
        reply(conn, 400, %{"message" => "folder not found"})
    end
  end

  defp route(conn, "GET", ["api", "dashboards", "uid", uid], _body, agent) do
    case Agent.get(agent, & &1.dashboards[uid]) do
      nil ->
        reply(conn, 404, %{"message" => "Dashboard not found"})

      d ->
        reply(conn, 200, %{
          "dashboard" => d.json,
          "meta" => %{"folderUid" => d.folder, "version" => d.version}
        })
    end
  end

  defp route(conn, "DELETE", ["api", "dashboards", "uid", uid], _body, agent) do
    case Agent.get_and_update(agent, fn s ->
           {s.dashboards[uid], update_in(s.dashboards, &Map.delete(&1, uid))}
         end) do
      nil -> reply(conn, 404, %{"message" => "Dashboard not found"})
      _ -> reply(conn, 200, %{"title" => uid, "message" => "Dashboard deleted"})
    end
  end

  defp route(conn, "GET", ["api", "datasources", "uid", uid], _body, agent) do
    case Agent.get(agent, & &1.datasources[uid]) do
      nil -> reply(conn, 404, %{"message" => "Data source not found"})
      ds -> reply(conn, 200, Map.delete(ds, "secureJsonData"))
    end
  end

  defp route(conn, "POST", ["api", "datasources"], body, agent) do
    ds = Jason.decode!(body)

    if Agent.get(agent, &Map.has_key?(&1.datasources, ds["uid"])) do
      reply(conn, 409, %{"message" => "data source with the same uid already exists"})
    else
      Agent.update(agent, &put_in(&1, [:datasources, ds["uid"]], ds))

      reply(conn, 200, %{
        "message" => "Datasource added",
        "datasource" => Map.delete(ds, "secureJsonData")
      })
    end
  end

  defp route(conn, "PUT", ["api", "datasources", "uid", uid], body, agent) do
    ds = Jason.decode!(body)
    Agent.update(agent, &put_in(&1, [:datasources, uid], ds))
    reply(conn, 200, %{"message" => "Datasource updated"})
  end

  defp route(conn, "POST", ["api", "live", "push", stream], body, agent) do
    Agent.update(agent, &%{&1 | pushes: [{stream, body} | &1.pushes]})
    send_resp(conn, 200, "")
  end

  defp route(conn, _method, _path, _body, _agent),
    do: reply(conn, 404, %{"message" => "Not found"})

  defp reply(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
