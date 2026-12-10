defmodule Ket.Obs.ProductMetrics.Sources do
  @moduledoc """
  The source catalog of product metrics (21 §5.4) and the one bounded analytics statement a computation runs.

  A metric is `source` + `measure` (+ `params`, + the chosen `labels`); the measure fixes the kind (`counter`,
  `gauge`, `histogram`) and the unit. Sources: `events`, `insight` (a saved trends insight: its series and
  breakdowns are the labels), `ai`, `flags`, `crashes`, `feedback`, `revenue`, `scripts`, `requests`, `users`.

  Params (validated by `validate/4`):

    * `filters`: `%{label => value}`, ≤ 20, each an equality or a `*` glob on one of the source's labels (events
      and users also `prop.<key>`); KEX has no SQL compiler, so this is the structured filter of the source
    * `event` (events): the event name or a `*` glob (a shorthand for `filters.event`)
    * `property` (events `sum` / `histogram`): the numeric event property
    * `window_s` (gauges, 60..2 592 000): the trailing window the gauge covers, default the metric's interval
      (`users.active` and the flag exposure gauges: one day)
    * `buckets` (histograms): 1..30 increasing upper bounds, default milliseconds 5..10 000
    * `insight_id` (insight): an `ins_` trends insight of the project

  `statement/3` writes the ClickHouse form every analytics reader writes; `Ket.Analytics` rewrites it for DuckDB and
  Doris, so all three compute the same values (the goldens pin it). Every value is a bound parameter.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Obs.ProductMetrics.Exposition
  alias Ket.Query.Prop
  alias Ket.Repo

  @error_statuses "('error', 'timeout', 'killed', 'effect_rejected')"
  @reversals "('refund_reversal', 'chargeback_reversal')"
  @ms_buckets [5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000]
  @max_rows 50_000
  @max_labels 10
  @max_filters 20
  # tables whose counters window on `received_at` (rows from SDK offline queues), and how late a row may arrive
  @received ["events", "crash_occurrences"]
  @late_ms 3 * 86_400_000
  @day 86_400
  @prop ~r/\Aprop\.[A-Za-z0-9_$.\-:]{1,200}\z/

  @tables %{
    "events" => %{
      "event" => "event",
      "platform" => "os",
      "country" => "country_code",
      "browser" => "browser",
      "device_type" => "device_type",
      "app_version" => "app_version",
      "sdk" => "lib"
    },
    "ai_requests" => %{
      "model" => "resolved_model",
      "alias" => "model_alias",
      "provider" => "provider",
      "status_class" => "concat(toString(intDiv(http_status, 100)), 'xx')",
      "key" => "toString(key_id)"
    },
    "flag_eval_counts" => %{"flag" => "flag_key", "variant" => "variant", "source" => "source"},
    "flag_exposures" => %{"flag" => "flag_key", "variant" => "variant"},
    "crash_occurrences" => %{
      "platform" => "platform",
      "release" => "release",
      "level" => "level",
      "handled" => "toString(handled)",
      "exception_type" => "exception_type",
      "app_version" => "app_version",
      "country" => "country_code"
    },
    "feedback" => %{"source" => "source", "question" => "question_id"},
    "revenue_events" => %{
      "provider" => "provider",
      "product" => "product",
      "plan" => "plan",
      "kind" => "kind",
      "country" => "country",
      "platform" => "platform",
      "currency" => "reporting_currency"
    },
    "script_invocations" => %{
      "script" => "toString(script_id)",
      "hook" => "hook",
      "hook_class" => "toString(hook_class)",
      "runtime" => "toString(runtime)",
      "status" => "toString(status)"
    },
    "request_traces" => %{
      "type" => "type",
      "route" => "route",
      "method" => "method",
      "status_class" => "concat(toString(intDiv(status, 100)), 'xx')",
      "keep_reason" => "keep_reason"
    }
  }

  # {source, title, [{measure, kind, table, value, unit, title, opts}]}; value: SQL, `:uniq` or `{:hist, x}`
  @catalog [
    {"events", "Events",
     [
       {"count", "counter", "events", "count()", nil, "Events", []},
       {"unique_users", "gauge", "events", :uniq, nil, "Unique users", []},
       {"sum", "counter", "events", :prop_sum, nil, "Property sum", [needs: ["property"]]},
       {"histogram", "histogram", "events", :prop_hist, nil, "Property distribution",
        [needs: ["property"]]}
     ]},
    {"insight", "Saved insight",
     [{"value", "gauge", nil, nil, nil, "Latest value", [needs: ["insight_id"]]}]},
    {"ai", "AI gateway",
     [
       {"requests", "counter", "ai_requests", "count()", nil, "Requests", []},
       {"errors", "counter", "ai_requests", "countIf(status != 'ok')", nil, "Errors", []},
       {"tokens", "counter", "ai_requests", "sum(input_tokens + output_tokens)", "tokens",
        "Tokens", []},
       {"input_tokens", "counter", "ai_requests", "sum(input_tokens)", "tokens", "Input tokens",
        []},
       {"output_tokens", "counter", "ai_requests", "sum(output_tokens)", "tokens",
        "Output tokens", []},
       {"cost", "counter", "ai_requests", "sum(cost_micros) / 1000000.0", "usd", "Cost", []},
       {"cache_hits", "counter", "ai_requests", "countIf(toString(cache) != 'none')", nil,
        "Cache hits", []},
       {"latency", "histogram", "ai_requests", {:hist, "latency_ms"}, "ms", "Latency", []},
       {"ttft", "histogram", "ai_requests", {:hist, "ttft_ms"}, "ms", "Time to first token",
        [where: "ttft_ms > 0"]}
     ]},
    {"flags", "Feature flags",
     [
       {"evaluations", "counter", "flag_eval_counts", "sum(evals)", nil, "Evaluations", []},
       {"exposures", "gauge", "flag_exposures", "sum(exposures)", nil, "Exposures",
        [window: @day]},
       {"exposed_users", "gauge", "flag_exposures", :uniq, nil, "Exposed users", [window: @day]}
     ]},
    {"crashes", "Crashes",
     [
       {"occurrences", "counter", "crash_occurrences", "count()", nil, "Occurrences", []},
       {"users", "gauge", "crash_occurrences", :uniq, nil, "Affected users", []}
     ]},
    {"feedback", "Feedback",
     [
       {"responses", "counter", "feedback", "count()", nil, "Responses", []},
       {"nps", "gauge", "feedback",
        "(countIf(rating >= 9) - countIf(rating <= 6)) * 100.0 / count()", nil, "NPS",
        [where: "rating_scale = 10 AND rating >= 0", fold: :avg]},
       {"csat", "gauge", "feedback", "countIf(rating >= 4) * 100.0 / count()", nil, "CSAT %",
        [where: "rating_scale = 5 AND rating >= 1", fold: :avg]}
     ]},
    {"revenue", "Revenue",
     [
       {"revenue", "counter", "revenue_events",
        "sumIf(reporting_amount_micros, reporting_amount_micros > 0 AND kind NOT IN #{@reversals}) / 1000000.0",
        nil, "Gross revenue", []},
       {"refunds", "counter", "revenue_events",
        "-sumIf(reporting_amount_micros, kind = 'refund') / 1000000.0", nil, "Refunds", []},
       {"payments", "counter", "revenue_events",
        "countIf(reporting_amount_micros > 0 AND kind NOT IN #{@reversals})", nil, "Payments", []}
     ]},
    {"scripts", "Scripts",
     [
       {"invocations", "counter", "script_invocations", "count()", nil, "Invocations", []},
       {"errors", "counter", "script_invocations", "countIf(status IN #{@error_statuses})", nil,
        "Errors", []},
       {"duration", "histogram", "script_invocations", {:hist, "wall_us / 1000.0"}, "ms",
        "Duration", []}
     ]},
    {"requests", "Request traces",
     [
       {"requests", "counter", "request_traces", "count()", nil, "Kept requests", []},
       {"errors", "counter", "request_traces", "countIf(status >= 500)", nil, "Server errors",
        []},
       {"duration", "histogram", "request_traces", {:hist, "duration_us / 1000.0"}, "ms",
        "Duration", []}
     ]},
    {"users", "Users",
     [{"active", "gauge", "events", :uniq, nil, "Active users", [window: @day]}]}
  ]

  @measures for {s, _t, ms} <- @catalog,
                {m, kind, table, value, unit, title, o} <- ms,
                into: %{},
                do:
                  {{s, m},
                   %{
                     source: s,
                     measure: m,
                     kind: kind,
                     table: table,
                     value: value,
                     unit: unit,
                     title: title,
                     needs: o[:needs] || [],
                     where: o[:where],
                     window: o[:window],
                     fold: o[:fold] || :sum
                   }}

  @doc "Every source key."
  def keys, do: for({s, _, _} <- @catalog, do: s)

  @doc "The most rows one statement reads (series before the guard)."
  def max_rows, do: @max_rows

  @doc "The default histogram bounds (milliseconds)."
  def default_buckets, do: @ms_buckets

  @doc "A measure's definition (`kind`, `table`, `unit`, `fold`, ...) or nil."
  @spec measure(String.t(), String.t()) :: map() | nil
  def measure(source, measure), do: Map.get(@measures, {source, measure})

  @doc """
  The catalog for `product_metrics.sources`: each source with its measures (kind, unit, required params), its
  labels (and whether `prop.<key>` labels apply) and the params it takes.
  """
  @spec catalog() :: [map()]
  def catalog do
    for {s, title, ms} <- @catalog do
      measures =
        for {m, kind, _t, _v, unit, mtitle, _o} <- ms do
          d = measure(s, m)

          %{
            key: m,
            title: mtitle,
            kind: kind,
            unit: unit,
            requires: d.needs,
            default_window_s: d.window
          }
        end

      %{
        key: s,
        title: title,
        measures: measures,
        labels: labels(s),
        property_labels: s in ["events", "users"],
        params: params(s)
      }
    end
  end

  defp labels("insight"), do: ["series", "breakdown"]

  defp labels(source) do
    {_s, _t, ms} = List.keyfind(@catalog, source, 0)

    ms
    |> Enum.flat_map(fn {_m, _k, table, _v, _u, _t, _o} -> Map.keys(@tables[table]) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp params("insight"), do: ["insight_id"]
  defp params("events"), do: ~w(event property filters window_s buckets)
  defp params("users"), do: ~w(filters window_s)
  defp params(_), do: ~w(filters window_s buckets)

  # --- validation ---------------------------------------------------------------------------------------------

  @doc """
  Checks `source`, `measure`, `kind` (nil: the measure's), `labels` and `params`: `{:ok, %{kind, labels,
  params}}` (params normalized) or `{:error, message}`.
  """
  @spec validate(String.t(), String.t(), String.t() | nil, list(), map()) ::
          {:ok, map()} | {:error, String.t()}
  def validate(source, measure, kind, labels, params) do
    with {:ok, m} <- fetch(source, measure),
         :ok <- kind_ok(m, kind),
         {:ok, labels} <- labels_ok(m, labels),
         {:ok, params} <- params_ok(m, params) do
      {:ok, %{kind: m.kind, labels: labels, params: params}}
    end
  end

  defp fetch(source, measure) do
    cond do
      source not in keys() -> {:error, "unknown source #{inspect(source)}"}
      m = measure(source, measure) -> {:ok, m}
      true -> {:error, "unknown measure #{inspect(measure)} of source #{source}"}
    end
  end

  defp kind_ok(_m, nil), do: :ok
  defp kind_ok(%{kind: k}, k), do: :ok
  defp kind_ok(m, k), do: {:error, "#{m.source}.#{m.measure} is a #{m.kind}, not a #{inspect(k)}"}

  defp labels_ok(_m, labels) when not is_list(labels), do: {:error, "labels must be a list"}

  defp labels_ok(_m, labels) when length(labels) > @max_labels,
    do: {:error, "at most #{@max_labels} labels"}

  defp labels_ok(m, labels) do
    case {Enum.reject(labels, &label?(m, &1)),
          Enum.uniq_by(labels, &Exposition.label_name/1) == labels} do
      {[], true} ->
        {:ok, labels}

      {[], false} ->
        {:error, "labels repeat (as Prometheus label names, e.g. prop.a.b and prop.a_b)"}

      {[bad | _], _} ->
        {:error, "#{inspect(bad)} is not a label of #{m.source}.#{m.measure}"}
    end
  end

  defp label?(%{source: "insight"}, l), do: l in ["series", "breakdown"]

  defp label?(%{table: "events"}, "prop." <> name = l) when is_binary(name),
    do: Regex.match?(@prop, l) and match?({:ok, _}, Prop.resolve("event", name))

  defp label?(%{table: t}, l), do: is_binary(l) and Map.has_key?(@tables[t], l)

  defp params_ok(_m, p) when not is_map(p), do: {:error, "params must be an object"}

  defp params_ok(m, p) do
    allowed = allowed_params(m)

    with [] <- Map.keys(p) -- allowed,
         [] <- Enum.reject(m.needs, &Map.has_key?(p, &1)) do
      Enum.reduce_while(p, {:ok, %{}}, &cast_param(m, &1, &2))
    else
      [k | _] when is_binary(k) ->
        if k in allowed,
          do: {:error, "params.#{k} is required"},
          else: {:error, "params.#{k} is not a param of #{m.source}.#{m.measure}"}
    end
  end

  defp cast_param(m, {k, v}, {:ok, acc}) do
    case param(m, k, v) do
      {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
      {:error, msg} -> {:halt, {:error, msg}}
    end
  end

  defp allowed_params(%{source: "insight"}), do: ["insight_id"]

  defp allowed_params(m) do
    base = ["filters"]
    base = if m.kind == "gauge", do: ["window_s" | base], else: base
    base = if m.kind == "histogram", do: ["buckets" | base], else: base
    if m.table == "events" and m.source == "events", do: ["event", "property" | base], else: base
  end

  defp param(_m, "insight_id", v) do
    if is_binary(v) and match?({:ok, _}, Ket.ID.decode(v, "ins")),
      do: {:ok, v},
      else: {:error, "params.insight_id must be an ins_ id"}
  end

  defp param(_m, "event", v) when is_binary(v) and byte_size(v) in 1..200, do: {:ok, v}
  defp param(_m, "event", _v), do: {:error, "params.event must be a name or glob of 1..200 bytes"}

  defp param(_m, "property", v) when is_binary(v) and byte_size(v) in 1..200 do
    case Prop.resolve("event", v) do
      {:ok, _} -> {:ok, v}
      _ -> {:error, "params.property is not a valid event property"}
    end
  end

  defp param(_m, "property", _v), do: {:error, "params.property must be a property name"}

  defp param(_m, "window_s", v) when is_integer(v) and v >= 60 and v <= 30 * @day, do: {:ok, v}
  defp param(_m, "window_s", _v), do: {:error, "params.window_s must be 60..2592000"}

  defp param(_m, "buckets", v) when is_list(v) and length(v) in 1..30 do
    if Enum.all?(v, &is_number/1) and v == Enum.sort(Enum.uniq(v)),
      do: {:ok, v},
      else: {:error, "params.buckets must be increasing numbers"}
  end

  defp param(_m, "buckets", _v), do: {:error, "params.buckets must be 1..30 numbers"}

  defp param(m, "filters", v) when is_map(v) and map_size(v) <= @max_filters do
    case Enum.find(v, fn {k, val} -> not (label?(m, k) and filter_value?(val)) end) do
      nil ->
        {:ok, v}

      {k, _} ->
        {:error, "params.filters.#{k} is not a label of the source or its value is not text"}
    end
  end

  defp param(_m, "filters", _v), do: {:error, "params.filters must be an object of ≤ 20 labels"}

  defp filter_value?(v), do: is_binary(v) and byte_size(v) <= 200

  # --- statements ---------------------------------------------------------------------------------------------

  @doc """
  The statement of one computation of `metric` (`source`, `measure`, `params`, `labels`) over `[from_ms, to_ms)`
  for `{env_uuid, database}`: `%{sql, params, hist: bounds | nil}`. Rows are the label values (in `labels` order)
  then `v` (the value; a histogram's count), and for a histogram `s` (the sum) and one cumulative count per bound.
  """
  @spec statement(map(), {String.t(), String.t()}, {integer(), integer()}) :: map()
  def statement(metric, {env, db}, {from_ms, to_ms}) do
    m = measure(metric.source, metric.measure)
    params = metric.params || %{}
    labels = metric.labels || []
    groups = Enum.map(labels, &label_sql(m.table, &1))
    {filters, fps} = filters_sql(m, params)
    {values, vps, bounds} = values_sql(m, params)

    select =
      (Enum.with_index(groups) |> Enum.map(fn {g, i} -> "#{g} AS g#{i}" end)) ++ values

    group =
      if groups == [],
        do: "",
        else: "\nGROUP BY " <> Enum.map_join(0..(length(groups) - 1), ", ", &"g#{&1}")

    table = "#{db}.#{m.table}"
    table = if m.table == "revenue_events", do: Ket.Analytics.dialect().final(table), else: table
    where = Enum.map_join(Enum.reject([m.where | filters], &is_nil/1), "", &"\n  AND #{&1}")

    sql = """
    SELECT #{Enum.join(select, ", ")}
    FROM #{table}
    WHERE env_id = {env:UUID}
      AND #{time_sql(m)}#{where}#{group}
    HAVING count() > 0
    ORDER BY v DESC
    LIMIT #{@max_rows + 1}
    """

    %{
      sql: sql,
      params:
        %{"env" => env, "from" => from_ms, "to" => to_ms}
        |> Map.merge(late_param(m, from_ms))
        |> Map.merge(Map.merge(fps, vps)),
      hist: bounds
    }
  end

  # SDK rows (offline queues) arrive with their original `ts`: counters and histograms window on the receive time,
  # so a row is counted when it lands, not lost in a window computed before it arrived
  defp time_sql(%{table: t, kind: k}) when t in @received and k != "gauge",
    do:
      "received_at >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND received_at < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ts >= fromUnixTimestamp64Milli({late:Int64}, 'UTC')"

  defp time_sql(%{table: t}), do: time_sql(t)

  defp time_sql("flag_exposures"),
    do:
      "day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC')) AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))"

  defp time_sql(_table),
    do:
      "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')"

  # shortcut: rows arriving more than @late_ms after their `ts` are not counted (the `ts` bound keeps partition
  # pruning); raise it if mobile SDKs flush older queues
  defp late_param(%{table: t, kind: k}, from_ms) when t in @received and k != "gauge",
    do: %{"late" => from_ms - @late_ms}

  defp late_param(_m, _from_ms), do: %{}

  defp label_sql("events", "prop." <> name) do
    {:ok, ref} = Prop.resolve("event", name)
    {sx, _present, _num} = Prop.exprs(ref)
    sx
  end

  defp label_sql(table, label), do: Map.fetch!(@tables[table], label)

  defp filters_sql(m, params) do
    filters = params["filters"] || %{}
    filters = if params["event"], do: Map.put(filters, "event", params["event"]), else: filters

    filters
    |> Enum.sort()
    |> Enum.with_index()
    |> Enum.map_reduce(%{}, fn {{label, value}, i}, ps ->
      col = label_sql(m.table, label)
      name = "f#{i}"

      # shortcut: `_` keeps its LIKE meaning (one character), as in alert rule filters
      if String.contains?(value, "*"),
        do: {"#{col} LIKE {#{name}:String}", Map.put(ps, name, String.replace(value, "*", "%"))},
        else: {"#{col} = {#{name}:String}", Map.put(ps, name, value)}
    end)
  end

  defp values_sql(%{value: :uniq}, _params),
    do: {["#{Ket.Analytics.dialect().uniq("user_id", :approx, nil)} AS v"], %{}, nil}

  defp values_sql(%{value: :prop_sum}, params), do: {["sum(#{prop_num(params)}) AS v"], %{}, nil}
  defp values_sql(%{value: :prop_hist} = m, params), do: hist(prop_num(params), m, params)
  defp values_sql(%{value: {:hist, x}} = m, params), do: hist(x, m, params)
  defp values_sql(%{value: sql}, _params), do: {["#{sql} AS v"], %{}, nil}

  defp prop_num(params) do
    {:ok, ref} = Prop.resolve("event", params["property"])
    {_sx, _present, num} = Prop.exprs(ref)
    num
  end

  defp hist(x, _m, params) do
    bounds = params["buckets"] || @ms_buckets

    counts =
      bounds
      |> Enum.with_index()
      |> Enum.map(fn {_b, i} -> "countIf(#{x} <= {b#{i}:Float64}) AS b#{i}" end)

    ps = bounds |> Enum.with_index() |> Map.new(fn {b, i} -> {"b#{i}", b * 1.0} end)
    {["countIf(#{x} IS NOT NULL) AS v", "sum(#{x}) AS s" | counts], ps, bounds}
  end

  @doc """
  The statement's rows as series: `%{labels, value}` (counter, gauge) or `%{labels, count, sum, buckets}`
  (histogram, `buckets` cumulative per bound), label values as text with script ids as slugs and key ids as key
  names.
  """
  @spec series([list()], map(), map(), String.t()) :: [map()]
  def series(rows, metric, stmt, env_id) do
    labels = metric.labels || []
    n = length(labels)
    names = names(rows, labels, metric, env_id)

    for row <- rows do
      {vals, rest} = Enum.split(row, n)

      ls =
        labels
        |> Enum.zip(vals)
        |> Map.new(fn {k, v} -> {k, Map.get(names, {k, to_text(v)}, to_text(v))} end)

      case {stmt.hist, rest} do
        {nil, [v | _]} ->
          %{labels: ls, value: num(v)}

        {_bounds, [c, s | bs]} ->
          %{labels: ls, count: num(c), sum: num(s), buckets: Enum.map(bs, &num/1)}
      end
    end
  end

  # script ids → slugs, key ids → names (the labels the alert rules show)
  defp names(rows, labels, metric, env_id) do
    m = measure(metric.source, metric.measure)

    for {label, i} <- Enum.with_index(labels),
        {label, m.table} in [{"script", "script_invocations"}, {"key", "ai_requests"}],
        reduce: %{} do
      acc ->
        ids = rows |> Enum.map(&to_text(Enum.at(&1, i))) |> Enum.uniq()
        Map.merge(acc, lookup(label, ids, env_id))
    end
  end

  defp lookup(_label, [], _env_id), do: %{}

  defp lookup("script", uuids, env_id) do
    ids = for u <- uuids, {:ok, b} <- [Ecto.UUID.dump(u)], do: Ket.ID.encode("scr", b)
    %{project_id: project} = Ket.Tenancy.get_environment(env_id)

    from(s in Ket.Scripts.Script,
      where: s.project_id == ^project and s.id in ^ids,
      select: {s.id, s.slug}
    )
    |> Repo.all()
    |> Map.new(fn {id, slug} -> {{"script", uuid_of(id, "scr")}, slug} end)
  end

  defp lookup("key", uuids, _env_id) do
    ids = for u <- uuids, {:ok, b} <- [Ecto.UUID.dump(u)], do: Ket.ID.encode("key", b)

    from(k in Ket.Keys.Key, where: k.id in ^ids, select: {k.id, k.name})
    |> Repo.all()
    |> Map.new(fn {id, name} -> {{"key", uuid_of(id, "key")}, name || id} end)
  end

  defp uuid_of(id, prefix) do
    {:ok, b} = Ket.ID.decode(id, prefix)
    Ecto.UUID.cast!(b)
  end

  defp to_text(nil), do: ""
  defp to_text(v) when is_binary(v), do: v
  defp to_text(v), do: to_string(v)

  defp num(nil), do: 0.0
  defp num(v) when is_number(v), do: v * 1.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)

  defp num(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> 0.0
    end
  end
end
