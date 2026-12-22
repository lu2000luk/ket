defmodule Ket.Test.FakeImports do
  @moduledoc """
  Fake Umami, Matomo and Plausible APIs for the polling imports (12 §9, #244, #245), Bandit on port 0. The answers
  are the recorded ones in `test/support/fixtures/imports/` (shapes of the vendors' docs and source), filtered and
  paged as the vendor does:

    * `umami(events, sessions, data)`: `/api/auth/login` (`ada` / `pw`, token `tok`), `/api/websites/:id` with its
      `events` (newest first, `startAt`/`endAt`), `sessions` and `event-data/:id`;
    * `matomo(visits)`: `POST /index.php`; `Live.getLastVisitsDetails` by `date` and `minTimestamp`, newest first,
      or the "Visits log is deactivated" error (`log_off/2`); the reports of the fixture otherwise;
    * `plausible(fun)`: `POST /api/v2/query`, answered by `fun.(query)`.

  `fail(f, list)` answers the next requests with those `{status, headers}` (`:pass`: as usual); `requests(f)` lists what came in;
  `put(f, key, value)` changes the data (`:same_page`: Umami ignores `page`).
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @dir Path.expand("fixtures/imports", __DIR__)

  def fixture(name), do: @dir |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  def umami(events, sessions, data \\ %{}),
    do: start(%{kind: :umami, events: events, sessions: sessions, data: data})

  def matomo(visits), do: start(%{kind: :matomo, visits: visits, log_off: false})
  def plausible(fun), do: start(%{kind: :plausible, answer: fun})

  defp start(state) do
    {:ok, agent} = Agent.start(fn -> Map.merge(state, %{fail: [], requests: []}) end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    f = %{agent: agent, bandit: bandit, url: "http://localhost:#{port}"}
    ExUnit.Callbacks.on_exit(fn -> stop(f) end)
    f
  end

  defp stop(%{agent: agent, bandit: bandit}) do
    if Process.alive?(bandit), do: Supervisor.stop(bandit)
    if Process.alive?(agent), do: Agent.stop(agent)
  end

  def put(%{agent: a}, key, value), do: Agent.update(a, &Map.put(&1, key, value))
  def log_off(f, off?), do: put(f, :log_off, off?)
  def fail(f, answers), do: put(f, :fail, answers)

  @doc "The requests so far, `{path or method, params}`, oldest first; the list is then empty."
  def requests(%{agent: a}),
    do: Agent.get_and_update(a, &{Enum.reverse(&1.requests), %{&1 | requests: []}})

  def init(agent), do: agent

  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    conn = fetch_query_params(conn)
    st = Agent.get(agent, & &1)
    {name, params} = seen(st.kind, conn, body)
    Agent.update(agent, &%{&1 | requests: [{name, params} | &1.requests]})

    case st.fail do
      [{status, headers} | rest] ->
        Agent.update(agent, &%{&1 | fail: rest})
        conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
        json(conn, status, %{"error" => "refused"})

      rest ->
        Agent.update(agent, &%{&1 | fail: Enum.drop(rest, 1)})
        auth = List.first(get_req_header(conn, "authorization"))
        params = if st[:same_page], do: Map.replace(params, "page", "1"), else: params
        {status, answer} = answer(st, name, params, auth)
        json(conn, status, answer)
    end
  end

  defp seen(:umami, conn, body),
    do:
      {Enum.join(conn.path_info, "/"),
       if(body == "", do: conn.query_params, else: Jason.decode!(body))}

  defp seen(:matomo, _conn, body) do
    q = URI.decode_query(body)
    {q["method"], q}
  end

  defp seen(:plausible, _conn, body), do: {"query", Jason.decode!(body)}

  # --- Umami

  defp answer(%{kind: :umami}, "api/auth/login", %{"username" => "ada", "password" => "pw"}, _),
    do: {200, %{"token" => "tok", "user" => %{}}}

  defp answer(%{kind: :umami}, _, _, auth) when auth != "Bearer tok",
    do: {401, %{"error" => %{"message" => "Unauthorized"}}}

  defp answer(%{kind: :umami} = st, "api/websites/" <> rest, q, _) do
    case String.split(rest, "/") do
      [id] -> {200, %{"id" => id, "name" => "Shop", "domain" => "shop.test"}}
      [_, "events"] -> {200, umami_page(st.events, "createdAt", q)}
      [_, "sessions"] -> {200, umami_page(st.sessions, "lastAt", q)}
      [_, "event-data", id] -> {200, st.data[id] || []}
    end
  end

  # --- Matomo

  defp answer(%{kind: :matomo}, _, %{"token_auth" => t}, _) when t != "matomo-token",
    do:
      {200,
       %{"result" => "error", "message" => "Unable to authenticate with the provided token."}}

  defp answer(%{kind: :matomo, log_off: true}, "Live.getLastVisitsDetails", _, _),
    do:
      {200, %{"result" => "error", "message" => "Visits log is deactivated in website settings"}}

  defp answer(%{kind: :matomo} = st, "Live.getLastVisitsDetails", q, _) do
    [from | to] = String.split(q["date"], ",")
    to = List.first(to) || from
    to = if to == "today", do: "9999-12-31", else: to
    from = if from == "today", do: Date.to_iso8601(Date.utc_today()), else: from
    min = String.to_integer(q["minTimestamp"] || "0")

    visits =
      st.visits
      |> Enum.filter(fn v ->
        last = v["lastActionTimestamp"]
        day = last |> DateTime.from_unix!() |> DateTime.to_date() |> Date.to_iso8601()
        last >= min and day >= from and day <= to
      end)
      |> Enum.sort_by(& &1["lastActionTimestamp"], :desc)
      |> Enum.drop(String.to_integer(q["filter_offset"] || "0"))
      |> Enum.take(String.to_integer(q["filter_limit"]))

    {200, visits}
  end

  defp answer(%{kind: :matomo}, method, _, _) do
    case fixture("matomo_reports")[method] do
      nil -> {200, %{"result" => "error", "message" => "The plugin is not activated"}}
      rows -> {200, rows}
    end
  end

  # --- Plausible

  defp answer(%{kind: :plausible}, _, _, auth) when auth != "Bearer stats-key",
    do: {401, %{"error" => "Invalid API key or site ID."}}

  defp answer(%{kind: :plausible} = st, _, q, _), do: st.answer.(q)

  defp umami_page(rows, field, q) do
    {from, to} = {String.to_integer(q["startAt"]), String.to_integer(q["endAt"])}
    {page, size} = {String.to_integer(q["page"]), String.to_integer(q["pageSize"])}

    rows =
      rows
      |> Enum.filter(fn r ->
        {:ok, at, _} = DateTime.from_iso8601(r[field])
        DateTime.to_unix(at, :millisecond) in from..to
      end)
      |> Enum.sort_by(& &1[field], :desc)

    %{
      "data" => rows |> Enum.drop((page - 1) * size) |> Enum.take(size),
      "count" => length(rows),
      "page" => page,
      "pageSize" => size,
      "isCapped" => false
    }
  end

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
