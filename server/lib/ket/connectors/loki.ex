defmodule Ket.Connectors.Loki do
  @moduledoc """
  The `loki` connector kind (12 §7.2): Loki's HTTP API (also Grafana Cloud Logs; base URL without the `loki/api/v1`
  prefix). Settings and credentials: `Ket.Connectors.Observability` (`tenant` is Loki's `X-Scope-OrgID`).

  Kind ops:

    * `query` (also `sql.query`) `[query, {time, limit, direction}]`: `GET loki/api/v1/query`
    * `query_range` / `queryRange` / `logs` `[query, {start, end, limit, direction, step}]`:
      `GET loki/api/v1/query_range` (`end` defaults to now, `start` to an hour before)
    * `labels` `[{start, end}]`, `label_values` / `labelValues` `[label, {start, end}]`

  `limit` is 1..5000 lines (Loki's default `max_entries_limit_per_query`; default 100), `direction` `backward`
  (default) or `forward`. Log queries reply `{result_type: "streams", streams: [{labels, entries: [[unix_seconds,
  line]]}], truncated}` with at most 5000 entries in all; metric queries (`rate(...)`, `count_over_time(...)`)
  reply like the prometheus kind (`series`).
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Observability, as: O
  alias Ket.Connectors.Prometheus
  alias Ket.Error

  @max_lines 5000
  @label ~r/\A[A-Za-z_][A-Za-z0-9_]{0,255}\z/

  @impl true
  def host(settings), do: O.host(settings)

  @impl true
  def validate(settings, creds), do: O.validate(settings, creds)

  @impl true
  def start(cfg), do: {:ok, cfg}

  @impl true
  def stop(_cfg), do: :ok

  @impl true
  def ping(cfg, timeout) do
    case O.get(cfg, "loki/api/v1/labels", %{}, %{timeout: timeout}) do
      {:ok, %{"status" => "success"}} -> :ok
      {:ok, _} -> {:error, "the reply is not a Loki API result"}
      {:error, {:connect, m}} -> {:error, m}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  @impl true
  def query(cfg, op, payload, opts), do: O.checked(fn -> run(cfg, op, payload, opts) end)

  defp run(cfg, op, p, opts) when op in ["query", "sql.query"] do
    a = O.args(p, "query")
    q = Map.merge(%{"query" => O.query_string(a)}, lines(a))

    q =
      case O.time(a, "time") do
        nil -> q
        t -> Map.put(q, "time", ns(t))
      end

    with {:ok, body} <- O.get(cfg, "loki/api/v1/query", q, opts), do: result(body)
  end

  defp run(cfg, op, p, opts) when op in ["query_range", "queryRange", "logs"] do
    a = O.args(p, "query")
    {from, to} = O.window(a)

    q =
      %{"query" => O.query_string(a), "start" => ns(from), "end" => ns(to)}
      |> Map.merge(lines(a))
      |> then(&if(a["step"], do: Map.put(&1, "step", step(a["step"])), else: &1))

    with {:ok, body} <- O.get(cfg, "loki/api/v1/query_range", q, opts), do: result(body)
  end

  defp run(cfg, "labels", p, opts) do
    a = O.args(p, "start")

    with {:ok, data} <- O.get(cfg, "loki/api/v1/labels", window(a), opts) |> data() do
      {:ok, %{labels: Enum.take(data, opts.max_rows), truncated: length(data) > opts.max_rows}}
    end
  end

  defp run(cfg, op, p, opts) when op in ["label_values", "labelValues"] do
    a = O.args(p, "label")
    label = O.name_arg(a, "label", true)
    unless label =~ @label, do: throw({:invalid, "label must be a Loki label name"})

    with {:ok, data} <-
           O.get(cfg, "loki/api/v1/label/#{label}/values", window(a), opts) |> data() do
      {:ok, %{values: Enum.take(data, opts.max_rows), truncated: length(data) > opts.max_rows}}
    end
  end

  defp run(_cfg, op, _p, _opts),
    do:
      throw(
        {:invalid,
         "loki connectors run query, query_range (logs), labels or label_values, not #{op}"}
      )

  defp lines(a) do
    dir =
      case a["direction"] do
        nil -> "backward"
        d when d in ["backward", "forward"] -> d
        _ -> throw({:invalid, "direction is backward or forward"})
      end

    %{"limit" => O.int(a, "limit", 1..@max_lines, 100), "direction" => dir}
  end

  defp window(a) do
    q = if a["start"], do: %{"start" => ns(O.time(a, "start"))}, else: %{}
    if a["end"], do: Map.put(q, "end", ns(O.time(a, "end"))), else: q
  end

  defp step(n) when is_number(n) and n > 0, do: O.secs(n)
  defp step(s) when is_binary(s) and byte_size(s) <= 16, do: s
  defp step(_), do: throw({:invalid, "step must be seconds or a duration like 1m"})

  defp ns(t), do: Integer.to_string(trunc(t * 1_000_000_000))

  defp data({:ok, %{"data" => d}}) when is_list(d), do: {:ok, d}
  defp data({:ok, _}), do: {:error, not_loki()}
  defp data(other), do: other

  defp not_loki, do: Error.new(:connector_error, "the reply is not a Loki API result")

  defp result(%{"data" => %{"resultType" => "streams", "result" => r}}) when is_list(r) do
    {streams, _left, truncated} =
      Enum.reduce_while(r, {[], @max_lines, false}, fn s, {acc, left, _} ->
        s = if is_map(s), do: s, else: %{}
        # malformed entries from a misbehaving upstream are dropped, never raised
        values = for [_, _ | _] = v <- List.wrap(s["values"]), do: v
        taken = Enum.take(values, left)
        labels = if is_map(s["stream"]), do: s["stream"], else: %{}
        entry = %{labels: labels, entries: Enum.map(taken, &entry/1)}
        left = left - length(taken)
        cut = length(taken) < length(values)

        if left == 0 or cut,
          do: {:halt, {[entry | acc], 0, cut or length(acc) + 1 < length(r)}},
          else: {:cont, {[entry | acc], left, false}}
      end)

    {:ok, %{result_type: "streams", streams: Enum.reverse(streams), truncated: truncated}}
  end

  defp result(%{"data" => %{"resultType" => _}} = body), do: Prometheus.result(body)
  defp result(_body), do: {:error, not_loki()}

  defp entry([ts, line | _]) do
    secs =
      case Integer.parse(to_string(ts)) do
        {n, _} -> n / 1_000_000_000
        :error -> nil
      end

    [secs, line]
  end
end
