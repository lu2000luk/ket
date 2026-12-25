defmodule Ket.Test.FakeStatusTools do
  @moduledoc """
  capd and Uptime Kuma as the `cap` and `uptime_kuma` kinds see them (12 §8, §10.1), Bandit on port 0, answering the
  recorded shapes in `test/fixtures/{cap,uptime_kuma}`:

    * `GET /share/<token>[/geo-stats]?chartDuration=…`, `GET /server/keys[/<key>[/geo-stats]]` with `Bot good`;
    * `POST /<siteKey>/siteverify`: secret `s3cret`; tokens ending in `ok` pass once, `old` are expired, `slow` never
      answer in time;
    * `GET /api/status-page/[heartbeat/]main`, `GET /api/push/pushtoken`.

  `put/3` overrides a path's answer (`{status, body}`), `log/1` lists `{method, path with query}` oldest first.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @fixtures Path.expand("../fixtures", __DIR__)
  @token "Abcdefghijklmnopqrstuvwxyz012345"

  def token, do: @token
  def fixture(name), do: @fixtures |> Path.join(name) |> File.read!()

  def start do
    {:ok, agent} = Agent.start(fn -> %{over: %{}, log: [], used: []} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    Application.put_env(:ket, Ket.Integrations.Http, allow_hosts: ["127.0.0.1"])
    fake = %{agent: agent, url: "http://127.0.0.1:#{port}"}

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:ket, Ket.Integrations.Http)
      Supervisor.stop(bandit)
      Agent.stop(agent)
    end)

    fake
  end

  def put(%{agent: a}, path, reply), do: Agent.update(a, &put_in(&1, [:over, path], reply))
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  def init(agent), do: agent

  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    conn = fetch_query_params(conn)
    path = conn.request_path
    full = if conn.query_string == "", do: path, else: path <> "?" <> conn.query_string
    Agent.update(agent, &%{&1 | log: [{conn.method, full} | &1.log]})

    {status, reply} =
      Agent.get(agent, & &1.over)[path] || route(conn, conn.path_info, body, agent)

    conn |> put_resp_content_type("application/json") |> send_resp(status, encode(reply))
  end

  defp encode(b) when is_binary(b), do: b
  defp encode(b), do: Jason.encode!(b)

  defp route(conn, ["share", @token], _, _), do: file("cap/share_#{range(conn)}.json")
  defp route(conn, ["share", @token, "geo-stats"], _, _), do: file("cap/geo_#{range(conn)}.json")

  defp route(_conn, ["share" | _], _, _),
    do: {404, %{success: false, error: "Share link not found or expired"}}

  defp route(conn, ["server", "keys" | rest], _, _) do
    case {get_req_header(conn, "authorization"), rest} do
      {["Bot good"], []} -> file("cap/keys.json")
      {["Bot good"], [_]} -> file("cap/key_#{range(conn)}.json")
      {["Bot good"], [_, "geo-stats"]} -> file("cap/geo_alltime.json")
      _ -> {401, %{success: false, error: "Unauthorized"}}
    end
  end

  defp route(_conn, [_key, "siteverify"], body, agent) do
    %{"secret" => secret, "response" => token} = Jason.decode!(body)

    cond do
      secret != "s3cret" -> {403, %{success: false, error: "Invalid site key or secret"}}
      String.ends_with?(token, "old") -> {403, %{success: false, error: "Token expired"}}
      String.ends_with?(token, "slow") -> late(agent)
      token in Agent.get(agent, & &1.used) -> {404, %{success: false, error: "Token not found"}}
      true -> passed(agent, token)
    end
  end

  defp route(_conn, ["api", "status-page", "heartbeat", "main"], _, _),
    do: file("uptime_kuma/heartbeat.json")

  defp route(_conn, ["api", "status-page", "main"], _, _),
    do: file("uptime_kuma/status_page.json")

  defp route(_conn, ["api", "push", "pushtoken"], _, _), do: {200, %{ok: true}}

  defp route(_conn, ["api", "push", _], _, _),
    do: {404, %{ok: false, msg: "Monitor not found or not active."}}

  defp route(_conn, _path, _, _), do: {404, %{ok: false}}

  defp passed(agent, token) do
    Agent.update(agent, &%{&1 | used: [token | &1.used]})
    {200, %{success: true, action: "signup", riskFlags: ["datacenter"]}}
  end

  # longer than the install's verify_timeout_ms (100)
  defp late(_agent) do
    Process.sleep(400)
    {200, %{success: true}}
  end

  defp range(conn), do: conn.query_params["chartDuration"]
  defp file(name), do: {200, fixture(name)}
end
