defmodule Ket.Test.FakeForge do
  @moduledoc """
  A forge API as a route table for `Ket.Forges` (14 §4), Bandit on port 0. Tests load recorded payloads from
  `test/support/fixtures/forges/` (`fixture/1`) and serve them per route; no forge is ever called.

    * `route(fake, method, path, response)`: `path` with or without its query string (the exact `path?query` is
      tried first). A response is `{status, body}`, `{status, headers, body}`, a list of those (served in order,
      the last one repeating), or a 1-arity function of `%{method, path, query, headers, body}`. A map or list
      body is sent as JSON. `$BASE` in a body or header is replaced by the fake's URL (paging links, downloads).
    * `log/1` lists `%{method, path, query, headers}` of every request, oldest first.
    * Unknown routes answer 404 `{"message": "Not Found"}`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @fixtures Path.expand("fixtures/forges", __DIR__)

  def start do
    {:ok, agent} = Agent.start(fn -> %{routes: %{}, log: [], url: nil} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    url = "http://127.0.0.1:#{port}"
    Agent.update(agent, &%{&1 | url: url})
    %{agent: agent, bandit: bandit, url: url}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  def route(%{agent: a}, method, path, response),
    do: Agent.update(a, &put_in(&1, [:routes, {method, path}], response))

  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  @doc "The requests to `path` (without query), oldest first."
  def calls(fake, method, path),
    do: Enum.filter(log(fake), &(&1.method == method and &1.path == path))

  @doc "A recorded payload, decoded: `fixture(\"github/releases\")` reads `fixtures/forges/github/releases.json`."
  def fixture(name),
    do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  # --- plug ---------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn, length: 10_000_000)

    req = %{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      headers: Map.new(conn.req_headers),
      body: body
    }

    url = Agent.get(agent, & &1.url)
    {status, headers, body} = req |> next_response(agent) |> resolve(req)
    {body, type} = encode(body)

    conn =
      Enum.reduce(headers, put_resp_content_type(conn, type, nil), fn {k, v}, c ->
        put_resp_header(c, k, String.replace(v, "$BASE", url))
      end)

    body = if type == "application/json", do: String.replace(body, "$BASE", url), else: body
    send_resp(conn, status, body)
  end

  # logs the request and pops the route's next response (a list serves in order, its last one repeating)
  defp next_response(req, agent) do
    Agent.get_and_update(agent, fn st ->
      st = %{st | log: [Map.delete(req, :body) | st.log]}
      full = if req.query == "", do: req.path, else: req.path <> "?" <> req.query
      key = Enum.find([{req.method, full}, {req.method, req.path}], &Map.has_key?(st.routes, &1))
      pop(key && st.routes[key], key, st)
    end)
  end

  defp pop(nil, _key, st), do: {{404, %{"message" => "Not Found"}}, st}
  defp pop([one], _key, st), do: {one, st}
  defp pop([first | rest], key, st), do: {first, put_in(st, [:routes, key], rest)}
  defp pop(other, _key, st), do: {other, st}

  defp resolve(fun, req) when is_function(fun, 1), do: resolve(fun.(req), req)
  defp resolve({s, b}, _req), do: {s, [], b}
  defp resolve({s, h, b}, _req), do: {s, h, b}

  defp encode(body) when is_binary(body), do: {body, "application/octet-stream"}
  defp encode(body), do: {Jason.encode!(body), "application/json"}
end
