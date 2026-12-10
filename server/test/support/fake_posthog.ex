defmodule Ket.Test.FakePostHog do
  @moduledoc """
  A fake PostHog query API for the `posthog` import kind (12 §9.2, #243), Bandit on port 0: `POST
  /api/projects/:id/query/` with a `HogQLQuery` answers rows of the given fixture (`[uuid, event, distinct_id,
  properties, timestamp, person_properties]`, ISO timestamps) filtered by the query's `values` (`after_ts` inclusive,
  `after_uuid` keyset, `to` exclusive) in `(timestamp, uuid)` order, up to the query's `LIMIT`. `SELECT 1` answers
  one row. Checks `Authorization: Bearer <key>`. `rate_limit(f, n)` makes the next `n` queries answer 429 with
  `Retry-After: 0`; `queries(f)` lists the request bodies.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  def start(rows, key) do
    sorted = Enum.sort_by(rows, &{Enum.at(&1, 4), Enum.at(&1, 0)})
    {:ok, agent} = Agent.start(fn -> %{rows: sorted, key: key, limited: 0, queries: []} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://localhost:#{port}"}
  end

  def stop(%{agent: agent, bandit: bandit}) do
    if Process.alive?(bandit), do: Supervisor.stop(bandit)
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  def rate_limit(%{agent: a}, n), do: Agent.update(a, &%{&1 | limited: n})
  def queries(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.queries))

  def init(agent), do: agent

  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    st = Agent.get(agent, & &1)

    cond do
      get_req_header(conn, "authorization") != ["Bearer " <> st.key] ->
        json(conn, 401, %{"detail" => "invalid key"})

      not match?(["api", "projects", _, "query"], conn.path_info) ->
        json(conn, 404, %{"detail" => "not found"})

      st.limited > 0 ->
        Agent.update(agent, &%{&1 | limited: &1.limited - 1})
        conn |> put_resp_header("retry-after", "0") |> json(429, %{"detail" => "throttled"})

      true ->
        q = Jason.decode!(body)
        Agent.update(agent, &%{&1 | queries: [q | &1.queries]})
        json(conn, 200, answer(q["query"], st.rows))
    end
  end

  defp answer(%{"query" => "SELECT 1"}, _rows), do: %{"results" => [[1]], "columns" => ["1"]}

  defp answer(%{"query" => sql} = q, rows) do
    v = q["values"] || %{}
    [_, limit] = Regex.run(~r/LIMIT (\d+)/, sql)

    picked =
      rows
      |> Enum.filter(fn [uuid, _, _, _, ts, _] ->
        (v["after_ts"] == nil or ts >= v["after_ts"]) and
          (v["after_uuid"] == nil or ts > v["after_ts"] or uuid > v["after_uuid"]) and
          (v["to"] == nil or ts < v["to"])
      end)
      |> Enum.take(String.to_integer(limit))

    %{
      "results" => picked,
      "columns" => ~w(uuid event distinct_id properties timestamp person.properties),
      "hasMore" => false
    }
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
