defmodule Ket.Test.FakeSentry do
  @moduledoc """
  The Sentry and GlitchTip web APIs as one fake for `Ket.Crashes.Imports` (12 §10.2, #246), Bandit on port 0,
  answering the recorded responses in `test/fixtures/sentry_api` (hand-built from Sentry's API docs and
  GlitchTip's source; no real token is involved). Every route wants `Authorization: Bearer tok`.

    * `GET /api/0/organizations/acme/issues/`: the `:issues` list (`lastSeen` newest first, only `lastSeen < end`
      when `end` is given), `limit` per page with a Sentry `Link` header (`cursor="0:<offset>:0"`); `link:
      :malformed` sends the header GlitchTip can produce (unquoted values), so the client must page by time.
    * `GET /api/0/organizations/acme/issues/{id}/events/`: the `{:events, id}` list, 2 per page with `Link`;
      without `full=true` (GlitchTip) only ids and dates.
    * `GET /api/0/issues/{id}/events/{event_id}/json/`: `{:json, event_id}` (GlitchTip's ingest-shaped event).
    * `PUT /api/0/organizations/acme/issues/{id}/` and `PUT /api/0/issues/{id}/`: recorded write-backs.
    * `POST /api/{project}/envelope/`: recorded forwarded envelopes.

  `log/1` lists `{method, path, query}`; `puts/1` and `envelopes/1` the recorded bodies.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @dir Path.expand("../fixtures/sentry_api", __DIR__)

  def fixture(name), do: @dir |> Path.join(name) |> File.read!() |> Jason.decode!()

  def start(state \\ %{}) do
    base = %{
      issues: fixture("issues.json"),
      events: %{"1001" => fixture("events_1001.json"), "1002" => fixture("events_1002.json")},
      json: %{},
      link: :ok,
      log: [],
      puts: [],
      envelopes: []
    }

    {:ok, agent} = Agent.start(fn -> Map.merge(base, state) end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}", port: port}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  def put(%{agent: a}, key, value), do: Agent.update(a, &Map.put(&1, key, value))
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))
  def puts(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.puts))
  def envelopes(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.envelopes))

  # --- plug ---------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)

    Agent.update(
      agent,
      &%{&1 | log: [{conn.method, conn.request_path, conn.query_params} | &1.log]}
    )

    state = Agent.get(agent, & &1)

    cond do
      String.ends_with?(conn.request_path, "/envelope/") ->
        envelope(conn, agent)

      get_req_header(conn, "authorization") != ["Bearer tok"] ->
        json(conn, 401, %{"detail" => "Invalid token"})

      true ->
        route(conn, conn.method, String.split(conn.request_path, "/", trim: true), state, agent)
    end
  end

  defp route(conn, "GET", ~w(api 0 organizations acme issues), state, _agent) do
    q = conn.query_params

    issues =
      state.issues
      |> Enum.sort_by(& &1["lastSeen"], :desc)
      |> Enum.filter(&(q["end"] == nil or before?(&1["lastSeen"], q["end"])))

    page(conn, issues, String.to_integer(q["limit"] || "100"), q, state.link)
  end

  defp route(
         conn,
         "GET",
         ["api", "0", "organizations", "acme", "issues", id, "events"],
         state,
         _agent
       ) do
    q = conn.query_params
    events = Map.get(state.events, id, [])

    events =
      if q["full"] == "true",
        do: events,
        else: Enum.map(events, &Map.take(&1, ~w(id eventID dateCreated groupID title)))

    page(conn, events, 2, q, :ok)
  end

  defp route(conn, "GET", ["api", "0", "issues", _id, "events", eid, "json"], state, _agent) do
    case state.json[eid] do
      nil -> json(conn, 404, %{"detail" => "Not found"})
      body -> json(conn, 200, body)
    end
  end

  defp route(conn, "PUT", path, _state, agent) when length(path) in [4, 6] do
    {:ok, body, conn} = read_body(conn)
    id = List.last(path)
    Agent.update(agent, &%{&1 | puts: [{conn.request_path, Jason.decode!(body)} | &1.puts]})
    json(conn, 200, Map.put(Jason.decode!(body), "id", id))
  end

  defp route(conn, _method, _path, _state, _agent),
    do: json(conn, 404, %{"detail" => "Not found"})

  defp envelope(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    auth = conn |> get_req_header("x-sentry-auth") |> List.first()
    Agent.update(agent, &%{&1 | envelopes: [{conn.request_path, auth, body} | &1.envelopes]})
    json(conn, 200, %{"id" => "ok"})
  end

  defp before?(a, b), do: compare(a, b) == :lt

  defp compare(a, b) do
    {:ok, a, _} = DateTime.from_iso8601(a)
    {:ok, b, _} = DateTime.from_iso8601(b)
    DateTime.compare(a, b)
  end

  # Sentry's cursor `<ms>:<offset>:<is_prev>`; only the offset matters here
  defp page(conn, items, limit, q, link_mode) do
    offset =
      case String.split(q["cursor"] || "0:0:0", ":") do
        [_, off, _] -> String.to_integer(off)
        _ -> 0
      end

    rows = items |> Enum.drop(offset) |> Enum.take(limit)
    more? = length(items) > offset + limit
    url = "http://fake#{conn.request_path}"

    link =
      case link_mode do
        :malformed ->
          ~s(<#{url}>; rel=previous; results=false, <#{url}>; rel=next; results=#{more?})

        _ ->
          ~s(<#{url}?cursor=0:#{max(offset - limit, 0)}:1>; rel="previous"; results="#{offset > 0}"; cursor="0:#{max(offset - limit, 0)}:1", ) <>
            ~s(<#{url}?cursor=0:#{offset + limit}:0>; rel="next"; results="#{more?}"; cursor="0:#{offset + limit}:0")
      end

    conn |> put_resp_header("link", link) |> json(200, rows)
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
