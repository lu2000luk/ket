defmodule Ket.Integrations.Obs.ClickHouse do
  @moduledoc """
  The OpenTelemetry Collector's ClickHouse exporter schema (21 §3.4, #398), read over ClickHouse's HTTP interface for
  kinds `hyperdx` and `otel_clickhouse`: `otel_traces`, `otel_logs` and the five `otel_metrics_*` tables, with
  configurable database and table names.

  Every statement is a GET with the SQL in `query`, which ClickHouse runs read-only whatever the user may do, and no
  setting is sent, so a user whose profile has `readonly = 1` works. Limits (`max_execution_time`, rows read) belong on
  that user's profile. Quota and concurrency errors (codes 201, 202) count as rate limits.

  Metrics: `metric_names` picks what a pull reads. A histogram, exponential histogram or summary `x` gives the points
  `x_count` and `x_sum`. A `metric_range` takes each series' last value per step, then aggregates.

  shortcut: attribute filters need the default `Map` columns; with the exporter's experimental `json: true` columns
  rows are read (nested objects are flattened) but attribute filters fail. Upgrade when the exporter makes JSON the
  default.
  """
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp}
  alias Ket.Obs.Query

  @vendor_page 1000
  @max_series 500
  @max_points 50_000
  @names 1000
  # trace ids per statement: the URL has to fit a proxy's request line
  @ids 100
  @all ~w(traces logs metrics)
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  # {setting, the exporter's default table, its value columns as {name suffix, column}}
  @metric_tables [
    {"gauge_table", "otel_metrics_gauge", [{"", "Value"}]},
    {"sum_table", "otel_metrics_sum", [{"", "Value"}]},
    {"histogram_table", "otel_metrics_histogram", [{"_count", "Count"}, {"_sum", "Sum"}]},
    {"exp_histogram_table", "otel_metrics_exp_histogram", [{"_count", "Count"}, {"_sum", "Sum"}]},
    {"summary_table", "otel_metrics_summary", [{"_count", "Count"}, {"_sum", "Sum"}]}
  ]

  @doc "The matrix rows of a kind that reads this schema (`export` is the kind's own)."
  def matrix,
    do: %{
      "push" => Obs.row(@all),
      "pull" => Obs.row(@all, @range),
      "federated" => Obs.row(@all, %{"page_size" => 10_000}),
      "backfill" => Obs.row(@all, @range)
    }

  @doc "The settings of a kind that reads this schema; `defaults` overrides a setting's default."
  def config_properties(defaults \\ %{}) do
    tables =
      for {key, default, _} <-
            @metric_tables ++
              [{"traces_table", "otel_traces", nil}, {"logs_table", "otel_logs", nil}],
          into: %{} do
        title = key |> String.replace("_", " ") |> String.capitalize()
        {key, name(title, defaults[key] || default)}
      end

    Map.merge(tables, %{
      "database" => name("Database", defaults["database"] || "default"),
      "metric_names" => %{
        "type" => "array",
        "title" => "Pulled metrics",
        "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "maxItems" => 50,
        "description" => "Metric names, e.g. http.server.request.duration"
      },
      "tenant" => nil,
      "bearer_token" => nil,
      "username" =>
        Common.text_setting("User", "A ClickHouse user that can read the tables", secret: true),
      "password" => Common.text_setting("Password", "", secret: true, maxLength: 4096)
    })
    |> Map.merge(Common.lookback_property())
  end

  defp name(title, default),
    do:
      Common.text_setting(title, "",
        pattern: "^[A-Za-z0-9_.-]+$",
        default: default,
        maxLength: 256
      )

  @doc "A cheap read of the traces table (`test/2`, `health/2`)."
  def check(inst, defaults) do
    case rows(
           inst,
           "SELECT count() AS n FROM (SELECT 1 FROM #{table(inst, "traces_table", defaults)} LIMIT 1)"
         ) do
      {:ok, _} -> :ok
      {:rate_limited, _} -> :ok
      failure -> Common.failed(failure)
    end
  end

  # --- pages --------------------------------------------------------------------------------------------------------

  @doc "One page of `pull/3` or `backfill/3`."
  def page(inst, %{signal: "metrics", from_ms: from, to_ms: to, limit: limit}, defaults) do
    case inst.config["metric_names"] || [] do
      [] ->
        Common.page(inst, "metrics", [], false)

      names ->
        conds = services(inst) ++ time("TimeUnix", from, to)

        # each list once, whatever number of metric tables reads it: the statement is part of the URL
        sql =
          "WITH names AS (SELECT arrayJoin([#{strings(names)}]) AS n), " <>
            "bases AS (SELECT arrayJoin([#{strings(bases(names))}]) AS n) " <>
            "SELECT name, service, unit, attributes, ts_ms, value " <>
            "FROM (#{union(inst, defaults, conds ++ ["MetricName IN (SELECT n FROM bases)"])}) " <>
            "WHERE name IN (SELECT n FROM names) OR base IN (SELECT n FROM names) " <>
            "ORDER BY ts_ms, name, service, toString(attributes)"

        with {:ok, rows, more?} <- paged(inst, sql, limit),
             do: Common.page(inst, "metrics", Enum.map(rows, &point/1), more?)
    end
  end

  def page(inst, %{signal: signal, from_ms: from, to_ms: to, limit: limit}, defaults) do
    with {:ok, items, more?} <-
           read(
             inst,
             signal,
             services(inst) ++ time("Timestamp", from, to),
             limit,
             "ASC",
             defaults
           ),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, "traces", conds, limit, dir, defaults) do
    sql = """
    SELECT toUnixTimestamp64Nano(Timestamp) AS start_ns, TraceId, SpanId, ParentSpanId, SpanName, SpanKind, ServiceName,
      ResourceAttributes, SpanAttributes, Duration, StatusCode, StatusMessage,
      arrayMap(t -> toUnixTimestamp64Nano(t), Events.Timestamp) AS event_ns, Events.Name AS event_name,
      Events.Attributes AS event_attributes, Links.TraceId AS link_trace, Links.SpanId AS link_span,
      Links.Attributes AS link_attributes
    FROM #{table(inst, "traces_table", defaults)}#{where(conds)}
    ORDER BY #{if dir == :longest, do: "Duration DESC", else: "Timestamp " <> dir}, SpanId
    """

    with {:ok, rows, more?} <- paged(inst, sql, limit) do
      spans = rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))
      {:ok, spans, more?}
    end
  end

  defp read(inst, "logs", conds, limit, dir, defaults) do
    sql = """
    SELECT toUnixTimestamp64Nano(Timestamp) AS time_ns, TraceId, SpanId, SeverityText, SeverityNumber, ServiceName, Body,
      ResourceAttributes, LogAttributes
    FROM #{table(inst, "logs_table", defaults)}#{where(conds)}
    ORDER BY Timestamp #{dir}, SpanId, Body
    """

    with {:ok, rows, more?} <- paged(inst, sql, limit), do: {:ok, Enum.map(rows, &log/1), more?}
  end

  # `names` also match without the _count / _sum suffix
  defp bases(names),
    do: names |> Enum.flat_map(&[&1, String.replace(&1, ~r/_(count|sum)\z/, "")]) |> Enum.uniq()

  # the metric tables as one set of points
  defp union(inst, defaults, conds) do
    for {key, _, columns} <- @metric_tables, {suffix, column} <- columns do
      name = if suffix == "", do: "toString(MetricName)", else: "concat(MetricName, '#{suffix}')"

      "SELECT toString(MetricName) AS base, #{name} AS name, toString(ServiceName) AS service, " <>
        "MetricUnit AS unit, Attributes AS attributes, " <>
        "toUnixTimestamp64Milli(toDateTime64(TimeUnix, 3)) AS ts_ms, toFloat64(#{column}) AS value " <>
        "FROM #{table(inst, key, defaults)}#{where(conds)}"
    end
    |> Enum.join(" UNION ALL ")
  end

  # --- client -------------------------------------------------------------------------------------------------------

  defp paged(inst, sql, limit) do
    Common.collect(limit, @vendor_page, 0, fn offset, size ->
      with {:ok, rows} <- rows(inst, sql <> " LIMIT #{size} OFFSET #{offset}"),
           do: {:ok, rows, Common.next_offset(offset, rows, size)}
    end)
  end

  # wait_end_of_query: an error after the first rows still answers with its status
  defp rows(inst, sql) do
    query = %{"query" => sql, "default_format" => "JSON", "wait_end_of_query" => 1}

    with {:ok, reply} <- Common.send_request(inst, "GET", "", query: query) do
      case {reply.headers["x-clickhouse-exception-code"], Common.decode(reply)} do
        {code, _} when code in ["201", "202"] ->
          {:rate_limited, nil}

        # UNKNOWN_TABLE, UNKNOWN_DATABASE: ClickHouse names the missing one
        {code, _} when code in ["60", "81"] ->
          {:error, "check the database and table settings: " <> String.slice(reply.body, 0, 300)}

        {_, {:ok, %{"data" => rows}}} when is_list(rows) ->
          {:ok, rows}

        {_, {:ok, _}} ->
          {:error, "the reply is not a ClickHouse result: base_url is its HTTP interface (:8123)"}

        {_, failure} ->
          failure
      end
    end
  end

  defp where([]), do: ""
  defp where(conds), do: " WHERE " <> Enum.join(conds, " AND ")

  defp time(column, from, to),
    do: [
      "#{column} >= fromUnixTimestamp64Milli(toInt64(#{from}))",
      "#{column} < fromUnixTimestamp64Milli(toInt64(#{to}))"
    ]

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: ["ServiceName IN (#{strings(only)})"]) ++
      if except == [], do: [], else: ["ServiceName NOT IN (#{strings(except)})"]
  end

  defp strings(list), do: Enum.map_join(list, ", ", &string/1)
  defp string(s), do: Common.sql_string(s, :backslash)

  defp table(inst, key, defaults) do
    {_, default, _} =
      List.keyfind(@metric_tables, key, 0) ||
        {key, %{"traces_table" => "otel_traces", "logs_table" => "otel_logs"}[key], nil}

    database = inst.config["database"] || defaults["database"] || "default"
    "#{ident(database)}.#{ident(inst.config[key] || defaults[key] || default)}"
  end

  # the settings' pattern allows no backtick; stripped anyway
  defp ident(name), do: "`" <> String.replace(name, ["`", "\\"], "") <> "`"

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp span(r) do
    start = Otlp.int(r["start_ns"]) || 0

    %{
      "trace_id" => Otlp.hex(r["TraceId"]),
      "span_id" => Otlp.hex(r["SpanId"]),
      "parent_span_id" => Otlp.hex(r["ParentSpanId"]),
      "name" => r["SpanName"],
      # Server on current exporters, SPAN_KIND_SERVER on older ones (as with the status)
      "kind" => Otlp.kind_number(r["SpanKind"]),
      "status_code" => status(r["StatusCode"]),
      "status_message" => r["StatusMessage"],
      "service" => service(r["ServiceName"]),
      "start_ns" => start,
      "end_ns" => start + (Otlp.int(r["Duration"]) || 0),
      "attributes" => Common.flatten(r["SpanAttributes"] || %{}),
      "resource" => resource(r),
      "events" =>
        for(
          {t, name, attrs} <- Enum.zip([r["event_ns"], r["event_name"], r["event_attributes"]]),
          do: %{
            "time_ns" => Otlp.int(t) || start,
            "name" => name,
            "attributes" => Common.flatten(attrs)
          }
        ),
      "links" =>
        for(
          {t, s, attrs} <- Enum.zip([r["link_trace"], r["link_span"], r["link_attributes"]]),
          t = Otlp.hex(t),
          s = Otlp.hex(s),
          do: %{"trace_id" => t, "span_id" => s, "attributes" => Common.flatten(attrs)}
        )
    }
  end

  defp status(c) when c in ["Error", "STATUS_CODE_ERROR"], do: 2
  defp status(c) when c in ["Ok", "STATUS_CODE_OK"], do: 1
  defp status(_), do: 0

  defp log(r) do
    text = r["SeverityText"] || ""
    number = Otlp.int(r["SeverityNumber"]) || 0

    %{
      "time_ns" => Otlp.int(r["time_ns"]) || 0,
      "service" => service(r["ServiceName"]),
      "severity_number" => if(number > 0, do: number, else: Common.severity_number(text)),
      "severity_text" => text,
      "body" => Common.text(r["Body"] || ""),
      "trace_id" => Otlp.hex(r["TraceId"]),
      "span_id" => Otlp.hex(r["SpanId"]),
      "attributes" => Common.flatten(r["LogAttributes"] || %{}),
      "resource" => resource(r)
    }
  end

  defp point(r),
    do: %{
      "name" => r["name"],
      "service" => service(r["service"]),
      "labels" => labels(r),
      "unit" => r["unit"] || "",
      "ts_ms" => Otlp.int(r["ts_ms"]),
      "value" => number(r["value"])
    }

  defp labels(r),
    do:
      (r["attributes"] || %{})
      |> Common.flatten()
      |> Map.new(fn {k, v} -> {k, Common.text(v)} end)

  defp resource(r),
    do: (r["ResourceAttributes"] || %{}) |> Common.flatten() |> Map.delete("service.name")

  defp service(s) when s in [nil, ""], do: "unknown_service"
  defp service(s), do: s

  # ClickHouse writes NaN and infinities as null
  defp number(n) when is_number(n), do: n * 1.0
  defp number(_), do: 0.0

  # --- normalized queries -------------------------------------------------------------------------------------------

  @doc "The kinds' `query/3` for normalized queries."
  def query(inst, %Query.TraceGet{trace_id: id} = q, defaults) do
    {from, to} = Common.trace_window(inst, q)
    conds = ["TraceId = " <> string(id) | time("Timestamp", from, to)]

    case read(inst, "traces", conds, 10_000, "ASC", defaults) do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, defaults) do
    conds =
      [
        q.service && "ServiceName = " <> string(q.service),
        q.span_name && "SpanName = " <> string(q.span_name),
        q.status && "StatusCode IN (#{strings(statuses(q.status))})"
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(attributes(q.attributes, "SpanAttributes"))
      |> Kernel.++(time("Timestamp", q.from_ms, q.to_ms))

    Common.search_traces(
      q,
      fn n, order ->
        dir = if order == :longest, do: :longest, else: "DESC"
        read(inst, "traces", conds, n, dir, defaults)
      end,
      fn ids, from, to, n ->
        ids |> Enum.chunk_every(@ids) |> whole(inst, time("Timestamp", from, to), n, defaults)
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, defaults) do
    conds =
      [
        q.services != [] && "ServiceName IN (#{strings(q.services)})",
        q.min_severity && "SeverityNumber >= #{q.min_severity}",
        q.max_severity && "SeverityNumber <= #{q.max_severity}",
        q.contains && "position(Body, #{string(q.contains)}) > 0",
        q.regex && "match(Body, #{string(q.regex)})",
        q.trace_id && "TraceId = " <> string(q.trace_id)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(attributes(q.attributes, "LogAttributes"))
      |> Kernel.++(time("Timestamp", q.from_ms, q.to_ms))

    dir = if q.direction == "forward", do: "ASC", else: "DESC"
    inst |> read("logs", conds, q.limit, dir, defaults) |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, defaults) do
    step = q.step_s * 1000
    matchers = Enum.map(q.matchers, fn {k, op, v} -> matcher(label(k), op, v) end)
    conds = ["name = " <> string(q.name) | matchers]
    named = "MetricName IN (#{strings(bases([q.name]))})"
    source = union(inst, defaults, [named | time("TimeUnix", q.from_ms, q.to_ms)])

    # the last value of each series per step, as PromQL reads an instant
    last =
      "SELECT intDiv(ts_ms, #{step}) * #{step} AS t, name, service, attributes, argMax(value, ts_ms) AS v " <>
        "FROM (#{source})#{where(conds)} GROUP BY t, name, service, attributes"

    case rows(inst, aggregate(last, q) <> " ORDER BY t LIMIT #{@max_points + 1}") do
      {:ok, rows} -> series(rows, q)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{name: nil} = q, defaults) do
    {table, column, time} = source(inst, q.signal, defaults)

    sql =
      "SELECT DISTINCT arrayJoin(mapKeys(#{column})) AS v FROM #{table}" <>
        where(time(time, q.from_ms, q.to_ms)) <> " ORDER BY v LIMIT #{@names}"

    fixed = %{"traces" => ["name"], "logs" => [], "metrics" => ["__name__"]}[q.signal]

    case rows(inst, sql) do
      {:ok, rows} -> {:ok, %{"names" => fixed ++ ["service.name" | Enum.map(rows, & &1["v"])]}}
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, defaults) do
    source = union(inst, defaults, time("TimeUnix", q.from_ms, q.to_ms))
    values(inst, label(name), "(#{source})", [])
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, defaults) do
    {table, column, time} = source(inst, signal, defaults)

    value =
      case name do
        n when n in ["service.name", "service_name"] -> "ServiceName"
        "name" when signal == "traces" -> "SpanName"
        n -> attribute(column, n)
      end

    values(inst, value, table, time(time, q.from_ms, q.to_ms))
  end

  def query(_inst, _q, _defaults),
    do: {:error, "this kind answers normalized queries (Ket.Obs.Query)"}

  # every span of the traces, up to `n`
  defp whole(chunks, inst, time, n, defaults) do
    Enum.reduce_while(chunks, {:ok, [], false}, fn ids, {:ok, acc, _more?} ->
      conds = ["TraceId IN (#{strings(ids)})" | time]

      case read(inst, "traces", conds, n - length(acc), "ASC", defaults) do
        {:ok, spans, false} -> {:cont, {:ok, acc ++ spans, false}}
        {:ok, spans, true} -> {:halt, {:ok, acc ++ spans, true}}
        failure -> {:halt, failure}
      end
    end)
  end

  defp values(inst, value, from, conds) do
    sql =
      "SELECT DISTINCT toString(#{value}) AS v FROM #{from}" <>
        where(["v != ''" | conds]) <> " ORDER BY v LIMIT #{@names}"

    case rows(inst, sql) do
      {:ok, rows} -> {:ok, %{"values" => Enum.map(rows, & &1["v"])}}
      failure -> Common.query_failed(failure)
    end
  end

  # shortcut: metric label names come from gauges and sums' table only, add the histograms when someone misses one
  defp source(inst, "metrics", defaults),
    do: {table(inst, "sum_table", defaults), "Attributes", "TimeUnix"}

  defp source(inst, "logs", defaults),
    do: {table(inst, "logs_table", defaults), "LogAttributes", "Timestamp"}

  defp source(inst, _traces, defaults),
    do: {table(inst, "traces_table", defaults), "SpanAttributes", "Timestamp"}

  defp statuses("error"), do: ["Error", "STATUS_CODE_ERROR"]
  defp statuses("ok"), do: ["Ok", "STATUS_CODE_OK"]
  defp statuses(_unset), do: ["Unset", "STATUS_CODE_UNSET", ""]

  defp attributes(pairs, column),
    do: for({k, v} <- pairs, do: "#{attribute(column, k)} = #{string(v)}")

  # the record's own attribute, else its resource's
  defp attribute(column, name) do
    k = string(name)
    "if(mapContains(#{column}, #{k}), #{column}[#{k}], ResourceAttributes[#{k}])"
  end

  defp label("__name__"), do: "name"
  defp label(k) when k in ["service.name", "service_name", "job"], do: "service"
  defp label(k), do: "attributes[#{string(k)}]"

  # PromQL matchers are anchored
  defp matcher(expr, "=~", v), do: "match(#{expr}, #{string("^(?:" <> v <> ")$")})"
  defp matcher(expr, "!~", v), do: "NOT match(#{expr}, #{string("^(?:" <> v <> ")$")})"
  defp matcher(expr, op, v), do: "#{expr} #{op} #{string(v)}"

  defp aggregate(last, %{aggregation: nil}),
    do: "SELECT t, name, service, attributes, v FROM (#{last})"

  defp aggregate(last, %{aggregation: agg, by: by}) do
    keys = by |> Enum.with_index() |> Enum.map(fn {k, i} -> {"k#{i}", label(k)} end)
    select = Enum.map_join(keys, fn {key, expr} -> ", #{expr} AS #{key}" end)
    group = Enum.map_join(keys, fn {key, _} -> ", #{key}" end)
    "SELECT t#{select}, #{agg}(v) AS v FROM (#{last}) GROUP BY t#{group}"
  end

  defp series(rows, q) do
    grouped = rows |> Enum.take(@max_points) |> Enum.group_by(&series_labels(&1, q))

    series =
      for {labels, points} <- Enum.take(grouped, @max_series) do
        %{
          "labels" => labels,
          "points" => Enum.map(points, &[Otlp.int(&1["t"]), number(&1["v"])])
        }
      end

    {:ok,
     %{
       "series" => series,
       "partial" => length(rows) > @max_points or map_size(grouped) > @max_series
     }}
  end

  defp series_labels(r, %{aggregation: nil}),
    do: Map.merge(labels(r), %{"__name__" => r["name"], "service.name" => r["service"]})

  defp series_labels(r, q),
    do: q.by |> Enum.with_index() |> Map.new(fn {k, i} -> {k, r["k#{i}"]} end)
end
