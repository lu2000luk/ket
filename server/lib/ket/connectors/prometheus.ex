defmodule Ket.Connectors.Prometheus do
  @moduledoc """
  The `prometheus` connector kind (12 §7.2): Prometheus' HTTP API, also Mimir, Thanos, VictoriaMetrics and Grafana
  Cloud Metrics (base URL up to the `api/v1` prefix, e.g. `https://prometheus-prod-01.grafana.net/api/prom`).
  Settings and credentials: `Ket.Connectors.Observability`.

  Kind ops (`[...]` = the script client's positional form, `Observability` reads the other shapes):

    * `query` (also `sql.query`, a script's `query(expr, opts)`): `GET api/v1/query` with `query`, optional `time`
    * `query_range` / `queryRange` `[query, {start, end, step}]`: `GET api/v1/query_range`; `end` defaults to now,
      `start` to an hour before, `step` (seconds or `15s`/`1m`/`1h`/`1d`) to range / 250; more than 11 000 steps
      per series is refused (Prometheus' own limit)
    * `series` `[match, {start, end}]`: `GET api/v1/series` (`match` a selector or a list of them)
    * `labels` `[{match, start, end}]`, `label_values` / `labelValues` `[label, {match, start, end}]`

  Query replies are `{result_type, series: [{labels, points: [[unix_seconds, value]]}], truncated, warnings}`
  (values are numbers, NaN and infinities null; a scalar is one series without labels), cut at 500 series and
  200 000 points per call (`truncated`). List replies are `{series | labels | values, truncated}` cut at
  `max_rows`. The call's timeout is also sent as Prometheus' own `timeout`.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Observability, as: O
  alias Ket.Error

  @max_series 500
  @max_points 200_000
  @max_steps 11_000
  @label ~r/\A[A-Za-z_][A-Za-z0-9_]{0,255}\z/
  @duration ~r/\A(\d+(?:\.\d+)?)(ms|s|m|h|d)\z/
  @units %{"ms" => 0.001, "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}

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
    case O.get(cfg, "api/v1/query", %{"query" => "vector(1)"}, %{timeout: timeout}) do
      {:ok, %{"status" => "success"}} -> :ok
      {:ok, _} -> {:error, "the reply is not a Prometheus query result"}
      {:error, {:connect, m}} -> {:error, m}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  @impl true
  def query(cfg, op, payload, opts), do: O.checked(fn -> run(cfg, op, payload, opts) end)

  defp run(cfg, op, p, opts) when op in ["query", "sql.query"] do
    a = O.args(p, "query")
    q = %{"query" => O.query_string(a), "timeout" => O.timeout_param(opts)}

    q =
      case O.time(a, "time") do
        nil -> q
        t -> Map.put(q, "time", O.secs(t))
      end

    with {:ok, body} <- O.get(cfg, "api/v1/query", q, opts), do: result(body)
  end

  defp run(cfg, op, p, opts) when op in ["query_range", "queryRange"] do
    a = O.args(p, "query")
    {from, to} = O.window(a)
    step = step(a, from, to)

    q = %{
      "query" => O.query_string(a),
      "start" => O.secs(from),
      "end" => O.secs(to),
      "step" => O.secs(step),
      "timeout" => O.timeout_param(opts)
    }

    with {:ok, body} <- O.get(cfg, "api/v1/query_range", q, opts),
         {:ok, r} <- result(body),
         do: {:ok, Map.merge(r, %{start: from, end: to, step: step})}
  end

  defp run(cfg, "series", p, opts) do
    a = O.args(p, "match")
    {from, to} = O.window(a)
    q = %{"match[]" => matchers(a, true), "start" => O.secs(from), "end" => O.secs(to)}

    with {:ok, %{"data" => data}} <-
           O.get(cfg, "api/v1/series", q, opts) |> shaped() do
      {:ok, list(:series, data, min(opts.max_rows, @max_series))}
    end
  end

  defp run(cfg, "labels", p, opts) do
    a = O.args(p, "match")

    with {:ok, %{"data" => data}} <-
           O.get(cfg, "api/v1/labels", optional_window(a), opts) |> shaped() do
      {:ok, list(:labels, data, opts.max_rows)}
    end
  end

  defp run(cfg, op, p, opts) when op in ["label_values", "labelValues"] do
    a = O.args(p, "label")
    label = O.name_arg(a, "label", true)
    unless label =~ @label, do: throw({:invalid, "label must be a Prometheus label name"})

    with {:ok, %{"data" => data}} <-
           O.get(cfg, "api/v1/label/#{label}/values", optional_window(a), opts) |> shaped() do
      {:ok, list(:values, data, opts.max_rows)}
    end
  end

  defp run(_cfg, op, _p, _opts),
    do:
      throw(
        {:invalid,
         "prometheus connectors run query, query_range, series, labels or label_values, not #{op}"}
      )

  # `match` (one selector or a list) and `start`/`end` when given
  defp optional_window(a) do
    q = if a["match"], do: %{"match[]" => matchers(a, false)}, else: %{}
    q = if a["start"], do: Map.put(q, "start", O.secs(O.time(a, "start"))), else: q
    if a["end"], do: Map.put(q, "end", O.secs(O.time(a, "end"))), else: q
  end

  defp matchers(a, required) do
    case a["match"] do
      m when is_binary(m) and m != "" ->
        [m]

      [_ | _] = ms when length(ms) <= 20 ->
        if Enum.all?(ms, &(is_binary(&1) and &1 != "" and byte_size(&1) <= 16_384)),
          do: ms,
          else: throw({:invalid, "match must be series selectors (strings)"})

      nil when not required ->
        []

      _ ->
        throw({:invalid, "match is required: a series selector or a list of at most 20"})
    end
  end

  defp step(a, from, to) do
    step =
      case a["step"] do
        nil -> max(Float.ceil((to - from) / 250), 1.0)
        n when is_number(n) and n > 0 -> n * 1.0
        s when is_binary(s) -> duration(s)
        _ -> throw({:invalid, "step must be seconds or a duration like 15s, 1m, 1h"})
      end

    if (to - from) / step > @max_steps,
      do: throw({:invalid, "the range has more than #{@max_steps} steps per series; raise step"}),
      else: step
  end

  defp duration(s) do
    case Regex.run(@duration, s) do
      [_, n, unit] ->
        {v, ""} = Float.parse(n)
        if v > 0, do: v * Map.fetch!(@units, unit), else: throw({:invalid, "step must be > 0"})

      nil ->
        throw({:invalid, "step must be seconds or a duration like 15s, 1m, 1h"})
    end
  end

  defp shaped({:ok, %{"data" => d} = body}) when is_list(d), do: {:ok, body}
  defp shaped({:ok, _}), do: {:error, not_prometheus()}
  defp shaped(other), do: other

  defp not_prometheus,
    do: Error.new(:connector_error, "the reply is not a Prometheus API result")

  defp list(key, data, max),
    do: %{key => Enum.take(data, max), truncated: length(data) > max}

  # --- results -----------------------------------------------------------------------------------------------------

  @doc """
  A Prometheus-shaped query reply (Prometheus, and Loki's metric queries) as `{result_type, series, truncated,
  warnings}`, cut at 500 series and 200 000 points.
  """
  def result(%{"data" => %{"resultType" => type, "result" => r}} = body) do
    {series, truncated} = r |> series(type) |> cut()

    {:ok,
     %{
       result_type: type,
       series: series,
       truncated: truncated,
       warnings: Enum.take(List.wrap(body["warnings"]), 20)
     }}
  end

  def result(_body), do: {:error, not_prometheus()}

  # malformed series and points from a misbehaving upstream are dropped, never raised
  defp series(r, "matrix") when is_list(r),
    do: for(%{} = s <- r, do: %{labels: labels(s["metric"]), points: points(s["values"])})

  defp series(r, "vector") when is_list(r),
    do: for(%{} = s <- r, do: %{labels: labels(s["metric"]), points: points([s["value"]])})

  defp series([_, _] = v, type) when type in ["scalar", "string"],
    do: [%{labels: %{}, points: points([v])}]

  defp series(_r, _type), do: []

  defp labels(%{} = m), do: m
  defp labels(_m), do: %{}

  defp points(values) when is_list(values), do: for([t, v] <- values, do: [t, O.num(v)])
  defp points(_values), do: []

  @doc "Series cut at 500 series and 200 000 points in all: `{series, truncated}`."
  def cut(series) do
    {acc, _n, _used, truncated} =
      Enum.reduce_while(series, {[], 0, 0, false}, fn s, {acc, n, used, _} ->
        points = length(s.points)

        cond do
          n >= @max_series ->
            {:halt, {acc, n, used, true}}

          used + points > @max_points ->
            s = %{s | points: Enum.take(s.points, @max_points - used)}
            {:halt, {[s | acc], n + 1, @max_points, true}}

          true ->
            {:cont, {[s | acc], n + 1, used + points, false}}
        end
      end)

    {Enum.reverse(acc), truncated}
  end
end
