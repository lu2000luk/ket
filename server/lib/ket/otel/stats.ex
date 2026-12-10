defmodule Ket.Otel.Stats do
  @moduledoc """
  Aggregates over the env's own telemetry for the dashboard's observability tiles (21 §7, #410): `red/3` (rate,
  errors and latency percentiles of traces over time), `log_volume/3` (log counts over time) and `web_vitals/3`
  (p75 of the browser SDK's web vital spans). Exact over the whole range, unlike a search page; the statements are
  ClickHouse-flavoured like `Ket.Otel.Read` and run on ClickHouse, DuckDB and Doris (goldens in
  `test/support/golden/<dialect>/otel`).

  Web vitals are the zero-duration spans `web_vital.<name>` (`lcp`, `inp`, `cls`, `fcp`, `ttfb`) the browser SDK
  sends (21 §6.2), with the measured value in attribute `web_vital.value` (ms; CLS unitless), the page in `url.path`,
  the device in `device.type` and the country in `geo.country.iso_code`.

  `opts` as `Ket.Otel.Read` (`:conn`, `:database`).
  """

  alias Ket.Error
  alias Ket.Otel.Read

  @quantiles [0.5, 0.95, 0.99]
  @max_rows 20_000
  @max_groups 10
  # name => {good up to, poor above} (web.dev thresholds)
  @vitals %{
    "lcp" => {2500, 4000},
    "inp" => {200, 500},
    "cls" => {0.1, 0.25},
    "fcp" => {1800, 3000},
    "ttfb" => {800, 1800}
  }
  @vital_order ~w(lcp inp cls fcp ttfb)
  @severities %{
    0 => "unspecified",
    1 => "trace",
    2 => "debug",
    3 => "info",
    4 => "warn",
    5 => "error",
    6 => "fatal"
  }

  @doc "The web vitals and their `{good, poor}` thresholds."
  def vitals, do: @vitals

  @doc """
  Trace RED of `env_id`: traces that started in `[from, to)` (`filters` as `Ket.Otel.Read.traces/3`: `service`,
  `name`, `q`, `errors`, `min_duration_ms`, `max_duration_ms`) per `step_ms` bucket, split by `breakdown` (`nil`,
  `:service` or `:name`, the root span's). `{:ok, %{groups, totals, truncated}}`: each group `%{key, points:
  [[bucket_ms, count, errors, p50, p95, p99]]}` (durations in ms), the `@max_groups` biggest; `totals` the whole
  range's `%{count, errors, p50, p95, p99}`.
  """
  @spec red(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def red(env_id, %{step_ms: step} = filters, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, rows} <- Read.run(opts, statement(:red, ed, {filters, step})),
         {:ok, [total]} <-
           Read.run(opts, statement(:red, ed, {Map.delete(filters, :breakdown), nil})) do
      {groups, truncated} =
        rows
        |> Enum.map(fn [b, g, n, err, qs] -> {g, [int(b), int(n), int(err) | ms(qs)]} end)
        |> grouped()

      [_, _, n, err, qs] = total
      [p50, p95, p99] = ms(qs)

      {:ok,
       %{
         groups: groups,
         totals: %{count: int(n), errors: int(err), p50: p50, p95: p95, p99: p99},
         truncated: truncated
       }}
    end
  end

  @doc """
  Log counts of `env_id` in `[from, to)` (`filters` as `Ket.Otel.Read.logs/3`) per `step_ms` bucket, split by
  `breakdown` (`nil`, `:severity` or `:service`). `{:ok, %{groups, total, truncated}}`, each group `%{key, points:
  [[bucket_ms, count]]}` (severity keys are the class names of `Ket.Otel.Read.severity/2`).
  """
  @spec log_volume(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def log_volume(env_id, %{step_ms: step} = filters, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, rows} <- Read.run(opts, statement(:log_volume, ed, {filters, step})) do
      sev? = filters[:breakdown] == :severity

      {groups, truncated} =
        rows
        |> Enum.map(fn [b, g, n] -> {volume_key(g, sev?), [int(b), int(n)]} end)
        |> grouped()

      total = rows |> Enum.map(&int(List.last(&1))) |> Enum.sum()
      {:ok, %{groups: groups, total: total, truncated: truncated}}
    end
  end

  defp volume_key(g, true), do: @severities[int(g)]
  defp volume_key(g, false), do: g

  @doc """
  The web vitals of `env_id` in `[from, to)`: `{:ok, [%{name, p75, count, good, poor, rating}]}` in the order LCP,
  INP, CLS, FCP, TTFB (a vital without samples has `count` 0 and `p75` nil). `filters`: `from`, `to`, `page`,
  `device`, `country`.
  """
  @spec web_vitals(String.t(), map(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def web_vitals(env_id, filters, opts \\ []) do
    with {:ok, ed} <- ed(env_id, opts),
         {:ok, rows} <- Read.run(opts, statement(:web_vitals, ed, filters)) do
      found = Map.new(rows, fn [name, n, p75, good, poor] -> {name, {n, p75, good, poor}} end)

      {:ok,
       Enum.map(@vital_order, fn v ->
         {n, p75, good, poor} = Map.get(found, "web_vital." <> v, {0, nil, 0, 0})
         p75 = num(p75)

         %{
           name: v,
           count: int(n),
           p75: p75,
           good: int(good),
           poor: int(poor),
           rating: rating(v, p75)
         }
       end)}
    end
  end

  defp rating(_v, nil), do: nil

  defp rating(v, p75) do
    {good, poor} = @vitals[v]

    cond do
      p75 <= good -> "good"
      p75 <= poor -> "needs_improvement"
      true -> "poor"
    end
  end

  # the biggest groups by count (the second point field), keyed in first-seen order
  defp grouped(keyed) do
    all =
      keyed
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {k, pts} -> %{key: k, points: Enum.sort(pts)} end)
      |> Enum.sort_by(
        &{-Enum.sum(Enum.map(&1.points, fn p -> Enum.at(p, 1) end)), to_string(&1.key)}
      )

    {Enum.take(all, @max_groups), length(all) > @max_groups}
  end

  # ---- statements ----

  @doc """
  The statement (`%{sql, params, settings}`) of `kind` (`:red`, `:log_volume`, `:web_vitals`) for `{env_uuid,
  database}` and the read's arguments, for the goldens.
  """
  @spec statement(atom(), {String.t(), String.t()}, term()) :: map()
  def statement(:red, {env, db}, {filters, step}) do
    {conds, params} = Read.trace_conds(filters)
    group = Map.get(%{service: "root_service", name: "root_name"}, filters[:breakdown], "''")
    {b, by} = bucket("s", step, group)
    qs = Ket.Analytics.dialect().quantiles("e - s", @quantiles, nil, :approx)

    sql = """
    SELECT #{b} AS b, #{group} AS g, count() AS n, countIf(errors > 0) AS err, #{qs} AS qs FROM (
    #{Read.trace_rollup(db, filters)}
    ) AS t
    WHERE #{Enum.join(conds, " AND ")}#{by}
    """

    stmt(sql, Map.merge(params, step_params(env, step)))
  end

  def statement(:log_volume, {env, db}, {filters, step}) do
    {conds, params} = Read.log_conds(filters)

    group =
      Map.get(
        %{severity: "intDiv(severity_number + 3, 4)", service: "service_name"},
        filters[:breakdown],
        "''"
      )

    {b, by} = bucket("toUnixTimestamp64Milli(ts)", step, group)

    sql = """
    SELECT #{b} AS b, #{group} AS g, count() AS n
    FROM #{db}.otel_logs
    WHERE #{Enum.join(["env_id = {env:UUID}" | conds], " AND ")}#{by}
    """

    stmt(sql, Map.merge(params, step_params(env, step)))
  end

  def statement(:web_vitals, {env, db}, filters) do
    d = Ket.Analytics.dialect()

    {conds, params} =
      [
        {filters[:page], "url.path", "page"},
        {filters[:device], "device.type", "device"},
        {filters[:country], "geo.country.iso_code", "country"}
      ]
      |> Enum.reject(fn {v, _, _} -> v in [nil, ""] end)
      # the key is a quoted literal (the dialect's JSON path), the value a parameter
      |> Enum.reduce({[], %{}}, fn {v, key, p}, {cs, ps} ->
        {cs ++ ["#{d.json_scalar("attrs", key)} = {#{p}:String}"], Map.put(ps, p, v)}
      end)

    names = Enum.map_join(@vital_order, ", ", &"'web_vital.#{&1}'")
    {good, poor} = thresholds()

    where =
      Enum.join(
        [
          "env_id = {env:UUID}",
          "name IN (#{names})",
          "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')",
          "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')" | conds
        ],
        " AND "
      )

    sql = """
    SELECT name, count() AS n, quantile(0.75)(v) AS p75, countIf(v <= #{good}) AS good,
           countIf(v > #{poor}) AS poor
    FROM (
      SELECT name, toFloat64OrNull(#{d.json_scalar("attrs", "web_vital.value")}) AS v FROM #{db}.otel_spans
      WHERE #{where}
    ) AS x
    WHERE v IS NOT NULL
    GROUP BY name
    """

    stmt(
      sql,
      Map.merge(params, %{
        "env" => env,
        "from" => DateTime.to_unix(filters.from, :millisecond),
        "to" => DateTime.to_unix(filters.to, :millisecond)
      })
    )
  end

  # the per-vital threshold of `v`, as a multiIf over the span name (constants, never input)
  defp thresholds do
    pick = fn i ->
      arms =
        Enum.map_join(@vital_order, ", ", fn v ->
          "name = 'web_vital.#{v}', #{elem(@vitals[v], i)}"
        end)

      "multiIf(#{arms}, 0)"
    end

    {pick.(0), pick.(1)}
  end

  # the bucket column and GROUP BY of a step (nil: the whole range in one row), the breakdown `group` grouped too
  defp bucket(_col, nil, _group), do: {"0", ""}

  defp bucket(col, _step, group) do
    by = if group == "''", do: "b", else: "b, g"

    {"intDiv(#{col} - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64}",
     "\nGROUP BY #{by}\nORDER BY b LIMIT {rows:UInt32}"}
  end

  defp step_params(env, nil), do: %{"env" => env}
  defp step_params(env, step), do: %{"env" => env, "step" => step, "rows" => @max_rows}

  defp stmt(sql, params), do: %{sql: sql, params: params, settings: []}

  defp ed(env_id, opts) do
    with {:ok, env} <- Read.env_uuid(env_id),
         {:ok, db} <- Read.database(opts),
         do: {:ok, {env, db}}
  end

  defp ms(qs) when is_list(qs), do: Enum.map(qs, &num/1)
  defp ms(_), do: [nil, nil, nil]

  defp num(nil), do: nil
  defp num(n) when is_number(n), do: n * 1.0

  defp num(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp num(_), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(s) when is_binary(s), do: String.to_integer(s)
  defp int(nil), do: 0
end
