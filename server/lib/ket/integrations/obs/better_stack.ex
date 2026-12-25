defmodule Ket.Integrations.Obs.BetterStack do
  @moduledoc """
  Kind `betterstack` (21 §3.3–§3.4, #399; Better Stack Telemetry): SQL over a source's collections through Better
  Stack's ClickHouse HTTP endpoint (`https://<region>-connect.betterstackdata.com`, a connection's user and password).
  Recent rows are in `remote(<source>_logs)` and `remote(<source>_spans)`, older ones in
  `s3Cluster(primary, <source>_s3)` (`_row_type` 1 and 3); both are read together. A row is its time `dt` and the event as
  JSON in `raw`: a span under `span`, its resource under `resource`. Metrics are the aggregation states of
  `remote(<source>_metrics)`, one row per 15 s, labels in the map `tags`.

  Export is OTLP protobuf to the source's ingesting host with its source token.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Saas}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @ids 100
  @names 1000
  @max_series 500
  @max_points 50_000
  @sample 200

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" =>
      Obs.row(@all, %{
        "page_size" => 10_000,
        "rate_limit" => "4 log and 20 metric queries at once"
      }),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => [
      "Better Stack does not document how an OpenTelemetry log is laid out in raw: message or body, level or severity_text, and the ids under span or at the top are all read"
    ]
  }

  # the JSON paths a value may be at, best first
  @service [
    ~w(resource attributes service.name),
    ~w(resource service.name),
    ~w(attributes service.name),
    ~w(service.name),
    ~w(service)
  ]
  @body [~w(message), ~w(body)]
  @level [~w(level), ~w(severity_text), ~w(severity)]
  @number [~w(severity_number)]
  @trace [~w(span trace_id), ~w(trace_id)]
  @span_id [~w(span span_id), ~w(span_id)]
  @log_fields ~w(dt level severity severity_text severity_number message body trace_id span_id span resource attributes
    service service.name observed_timestamp)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Better Stack",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Better Stack; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    names = %{
      "metric_names" => Saas.list_setting("Pulled metrics", "e.g. redis_connected_clients")
    }

    Saas.config_schema(
      __MODULE__,
      [],
      names
      |> Saas.metric_properties(15)
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "base_url" =>
          Common.text_setting(
            "Query URL",
            "For reading, e.g. https://eu-nbg-2-connect.betterstackdata.com (Integrations, Connect ClickHouse HTTP client)",
            format: "uri"
          ),
        "source" =>
          Common.text_setting(
            "Source table",
            "For reading, e.g. t123456_production (the source's settings, without _logs)",
            pattern: "^[A-Za-z0-9_]+$",
            maxLength: 128
          ),
        "export_endpoint" =>
          Common.text_setting(
            "Ingesting host",
            "For sending, e.g. https://s123.eu-nbg-2.betterstackdata.com",
            format: "uri"
          ),
        "username" => Saas.secret_setting("Connection user", "For reading"),
        "password" => Saas.secret_setting("Connection password", "For reading"),
        "source_token" => Saas.secret_setting("Source token", "For sending Ket's data")
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    now = System.system_time(:millisecond)
    window = {ns(now - 900_000), ns(now)}

    with {:ok, source} <- source(inst) do
      sql =
        "SELECT count() AS n FROM (SELECT dt FROM remote(#{source}_logs) WHERE #{during(window)} LIMIT 1)"

      inst |> rows(sql) |> Saas.reachable(%{"source" => source})
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    Common.otlp_guide(
      "betterstack",
      (inst && inst.config["export_endpoint"]) || "https://<ingesting-host>",
      [{"Authorization", "Bearer <SOURCE_TOKEN>"}],
      [
        "The ingesting host and the source token are in the source's settings (Better Stack, Telemetry, Sources).",
        "Create the source with the OpenTelemetry platform: one source takes traces, logs and metrics."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, :pull, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, :backfill, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    with {:ok, token} <-
           Saas.secret(inst, "source_token", "Better Stack, Telemetry, Sources, your source") do
      if inst.config["export_endpoint"],
        do: Saas.otlp_wire(inst, signal, req, nil, [{"authorization", "Bearer " <> token}]),
        else:
          {:error,
           "export_endpoint is not set: use the source's ingesting host (Better Stack, Telemetry, Sources)"}
    end
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, mode, %{signal: "metrics"} = req) do
    names = inst.config["metric_names"] || []
    queries = if names == [], do: [], else: [names]

    Saas.metric_page(inst, mode, req, queries, fn names, window ->
      with {:ok, source} <- source(inst),
           {:ok, rows} <- rows(inst, series_sql(source, one_of("name", names), "avg", window)) do
        {:ok,
         for(
           %{"v" => v} = r when is_number(v) <- rows,
           do: Saas.point(r["name"], labels(r), Otlp.int(r["t"]), v)
         )}
      end
    end)
  end

  defp page(inst, _mode, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <- read(inst, signal, services(inst), {from, to}, limit, :asc),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, signal, conds, {from, to}, limit, :longest) do
    with {:ok, source} <- source(inst) do
      sql = events_sql(source, signal, conds, {ns(from), ns(to)})

      case rows(inst, sql <> " ORDER BY #{duration()} DESC LIMIT #{limit}") do
        {:ok, rows} -> {:ok, items(signal, rows), length(rows) >= limit}
        failure -> Common.failed(failure)
      end
    end
  end

  defp read(inst, signal, conds, {from, to}, limit, dir) do
    with {:ok, source} <- source(inst),
         read = fn window, n ->
           sql = events_sql(source, signal, conds, window)
           rows(inst, sql <> " ORDER BY dt #{dir} LIMIT #{n}")
         end,
         time = &Otlp.int(&1["ns"]),
         window = {ns(from), ns(to)},
         {:ok, rows, more?} <-
           Common.collect_by_time(limit, @vendor_page, window, dir, time, read),
         do: {:ok, items(signal, rows), more?}
  end

  # the filters are in both halves, so each collection drops its rows early
  defp events_sql(source, signal, conds, window) do
    {hot, type} = if signal == "logs", do: {"logs", 1}, else: {"spans", 3}
    where = Enum.join([during(window) | conds], " AND ")

    "SELECT toUnixTimestamp64Nano(toDateTime64(dt, 9)) AS ns, raw FROM (" <>
      "SELECT dt, raw FROM remote(#{source}_#{hot}) WHERE #{where} UNION ALL " <>
      "SELECT dt, raw FROM s3Cluster(primary, #{source}_s3) WHERE _row_type = #{type} AND #{where})"
  end

  defp during({from, to}),
    do:
      "dt >= fromUnixTimestamp64Nano(toInt64(#{from})) AND dt < fromUnixTimestamp64Nano(toInt64(#{to}))"

  defp ns(ms), do: ms * 1_000_000

  defp source(inst) do
    case inst.config["source"] do
      s when is_binary(s) and s != "" ->
        {:ok, String.replace(s, ~r/[^A-Za-z0-9_]/, "")}

      _ ->
        {:error,
         "source is not set: the table name in the source's settings, e.g. t123456_production"}
    end
  end

  defp rows(inst, sql) do
    with {:ok, url} <- query_url(inst),
         {:ok, reply} <-
           Common.send_request(put_in(inst.config["base_url"], url), "POST", "",
             body: sql <> " FORMAT JSON",
             headers: %{"content-type" => "text/plain"}
           ) do
      case {reply.headers["x-clickhouse-exception-code"], Common.decode(reply)} do
        # too many queries at once
        {code, _} when code in ["201", "202"] ->
          {:rate_limited, nil}

        {code, _} when code in ["60", "81"] ->
          {:error, "check the source setting: " <> String.slice(to_string(reply.body), 0, 300)}

        {_, {:ok, %{"data" => rows}}} when is_list(rows) ->
          {:ok, rows}

        {_, {:ok, _}} ->
          {:error, "the reply is not a ClickHouse result: check the query URL"}

        {_, failure} ->
          failure
      end
    end
  end

  defp query_url(inst) do
    case {inst.config["base_url"], inst.credentials["username"]} do
      {url, user} when is_binary(url) and is_binary(user) ->
        {:ok, url}

      _ ->
        {:error,
         "reads need base_url, username and password: create a connection in Better Stack (Integrations, Connect ClickHouse HTTP client)"}
    end
  end

  # --- SQL ----------------------------------------------------------------------------------------------------------

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: [one_of(first(@service), only)]) ++
      if except == [], do: [], else: ["NOT " <> one_of(first(@service), except)]
  end

  defp one_of(expr, values), do: "#{expr} IN (#{Enum.map_join(values, ", ", &string/1)})"
  defp string(s), do: Common.sql_string(s, :backslash)

  # numbers and booleans as text too
  defp json(path),
    do: "JSONExtract(raw, #{Enum.map_join(path, ", ", &string/1)}, 'Nullable(String)')"

  # the first path that holds something
  defp first(paths),
    do: "coalesce(#{Enum.map_join(paths, ", ", &"nullIf(#{json(&1)}, '')")}, '')"

  defp span(field), do: json(["span" | field])

  defp duration,
    do:
      "(JSONExtract(raw, 'span', 'end_time_unix_nano', 'UInt64') - JSONExtract(raw, 'span', 'start_time_unix_nano', 'UInt64'))"

  # an id in the text of the row first: ClickHouse then parses the JSON of matching rows only
  defp id_is(paths, id), do: "raw LIKE #{string("%#{id}%")} AND #{first(paths)} = #{string(id)}"

  defp attribute({k, v}, signal), do: "#{first(places(k, signal))} = #{string(v)}"

  defp places("service.name", _signal), do: @service

  defp places(k, "logs"),
    do: [["attributes", k], [k], ["resource", "attributes", k], ["resource", k]]

  defp places(k, _traces),
    do: [["span", "attributes", k], ["resource", "attributes", k], ["resource", k]]

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items(signal, rows) do
    parsed =
      for r <- rows, {:ok, %{} = raw} <- [parse(r["raw"])], do: {Otlp.int(r["ns"]) || 0, raw}

    case signal do
      "logs" -> Enum.map(parsed, &log/1)
      _ -> parsed |> Enum.map(&span_item/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))
    end
  end

  defp parse(%{} = raw), do: {:ok, raw}
  defp parse(raw) when is_binary(raw), do: Jason.decode(raw)
  defp parse(_), do: :error

  defp span_item({ns, raw}) do
    s = object(raw["span"])
    start = Otlp.int(s["start_time_unix_nano"]) || ns
    status = object(s["status"])

    %{
      "trace_id" => Otlp.hex(s["trace_id"]),
      "span_id" => Otlp.hex(s["span_id"]),
      "parent_span_id" => Otlp.hex(s["parent_span_id"]),
      "name" => s["name"],
      "kind" => Otlp.kind_number(s["kind"]),
      "status_code" => Map.get(%{"error" => 2, "ok" => 1}, status["code"], 0),
      "status_message" => status["message"] || "",
      "service" => service(raw),
      "start_ns" => start,
      "end_ns" => Otlp.int(s["end_time_unix_nano"]) || start,
      "attributes" => Common.flatten(object(s["attributes"])),
      "resource" => resource(raw),
      "events" =>
        for(
          %{} = e <- List.wrap(s["events"]),
          do: %{
            "time_ns" => Otlp.int(e["time_unix_nano"]) || start,
            "name" => e["name"] || "",
            "attributes" => Common.flatten(object(e["attributes"]))
          }
        )
    }
  end

  defp log({ns, raw}) do
    text = raw |> find(@level) |> to_string()

    %{
      "time_ns" => ns,
      "service" => service(raw),
      "severity_number" => Otlp.int(find(raw, @number)) || Common.severity_number(text),
      "severity_text" => text,
      "body" => Common.text(find(raw, @body) || ""),
      "trace_id" => Otlp.hex(find(raw, @trace)),
      "span_id" => Otlp.hex(find(raw, @span_id)),
      # a structured log has its fields at the top, an OpenTelemetry one under attributes
      "attributes" =>
        raw
        |> Map.drop(@log_fields)
        |> Map.merge(object(raw["attributes"]))
        |> Common.flatten(),
      "resource" => resource(raw)
    }
  end

  defp service(raw), do: find(raw, @service) || "unknown_service"

  defp find(raw, paths), do: Enum.find_value(paths, &present(at(raw, &1)))

  defp at(v, []), do: v
  defp at(%{} = v, [key | path]), do: at(v[key], path)
  defp at(_v, _path), do: nil

  defp present(v) when v in [nil, ""], do: nil
  defp present(v), do: v

  defp resource(raw) do
    r = object(raw["resource"])

    r
    |> Map.delete("attributes")
    |> Map.merge(object(r["attributes"]))
    |> Common.flatten()
    |> Map.delete("service.name")
  end

  defp object(%{} = m), do: m
  defp object(_), do: %{}

  # --- metrics ------------------------------------------------------------------------------------------------------

  # one row per series and step; each aggregation has a state column of its own
  defp series_sql(source, cond, agg, {from, to, step}) do
    value =
      case agg do
        "min" -> "minMerge(value_min)"
        "max" -> "maxMerge(value_max)"
        "count" -> "countMerge(events_count)"
        _ -> "avgMerge(value_avg)"
      end

    "SELECT intDiv(toUnixTimestamp64Milli(toDateTime64(dt, 3)), #{step}) * #{step} AS t, name, tags, " <>
      "toFloat64(#{value}) AS v FROM remote(#{source}_metrics) " <>
      "WHERE #{cond} AND #{during({ns(from), ns(to)})} GROUP BY t, name, tags ORDER BY t LIMIT #{@max_points + 1}"
  end

  # NULL labels of a missing key are left out
  defp labels(r) do
    for {k, v} <- object(r["tags"]), v not in [nil, ""], into: %{}, do: {k, Common.text(v)}
  end

  defp label("__name__"), do: "name"
  defp label(k), do: "ifNull(label(#{string(k)}), '')"

  # PromQL matchers are anchored
  defp matcher({k, "=~", v}), do: "match(#{label(k)}, #{string("^(?:" <> v <> ")$")})"
  defp matcher({k, "!~", v}), do: "NOT match(#{label(k)}, #{string("^(?:" <> v <> ")$")})"
  defp matcher({k, op, v}), do: "#{label(k)} #{op} #{string(v)}"

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    conds = [id_is([~w(span trace_id)], id)]

    case read(inst, "traces", conds, Common.trace_window(inst, q), 10_000, :asc) do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    conds =
      [
        q.service && "#{first(@service)} = #{string(q.service)}",
        q.span_name && "#{span(["name"])} = #{string(q.span_name)}",
        q.status &&
          "ifNull(nullIf(#{span(["status", "code"])}, ''), 'unset') = #{string(q.status)}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute(&1, "traces")))

    Common.search_traces(
      q,
      fn n, order ->
        order = if order == :longest, do: :longest, else: :desc
        read(inst, "traces", conds, {q.from_ms, q.to_ms}, n, order)
      end,
      fn ids, from, to, n ->
        Common.whole(ids, @ids, n, fn ids, n ->
          read(inst, "traces", [one_of(span(["trace_id"]), ids)], {from, to}, n, :asc)
        end)
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    conds =
      [
        q.services != [] && one_of(first(@service), q.services),
        severity(q),
        q.contains && "position(#{first(@body)}, #{string(q.contains)}) > 0",
        q.regex && "match(#{first(@body)}, #{string(q.regex)})",
        q.trace_id && id_is(@trace, q.trace_id)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute(&1, "logs")))

    dir = if q.direction == "forward", do: :asc, else: :desc
    inst |> read("logs", conds, {q.from_ms, q.to_ms}, q.limit, dir) |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, _opts) do
    cond = Enum.join(["name = #{string(q.name)}" | Enum.map(q.matchers, &matcher/1)], " AND ")

    with {:ok, source} <- source(inst),
         sql = series_sql(source, cond, q.aggregation, {q.from_ms, q.to_ms, q.step_s * 1000}),
         {:ok, rows} <- rows(inst, sql) do
      rows
      |> Enum.group_by(&asked_labels(&1, q))
      |> Enum.take(@max_series)
      |> Enum.map(fn {labels, rows} -> {labels, combine(rows, q.aggregation)} end)
      |> Saas.series(length(rows) > @max_points)
    else
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: nil} = q, _opts),
    do: distinct(inst, q, "metrics", "arrayJoin(mapKeys(tags))", "names", ["__name__"])

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts),
    do: distinct(inst, q, "metrics", label(name), "values", [])

  # shortcut: attribute names come from the newest 200 rows, since they are keys of a JSON text; read more when a rare
  # one is missed
  def query(inst, %Query.Labels{signal: signal, name: nil} = q, _opts) do
    case read(inst, signal, [], {q.from_ms, q.to_ms}, @sample, :desc) do
      {:ok, items, _more?} ->
        names =
          items
          |> Enum.flat_map(&(Map.keys(&1["attributes"]) ++ Map.keys(&1["resource"])))
          |> Enum.uniq()

        {:ok, %{"names" => ["service.name" | Enum.sort(names)]}}

      failure ->
        Common.query_failed(failure)
    end
  end

  # shortcut: values come from the recent rows only (remote), add the archive when an old value is missed
  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    table = if signal == "logs", do: "logs", else: "spans"
    distinct(inst, q, table, first(places(name, signal)), "values", [])
  end

  def query(_inst, _q, _opts),
    do: {:error, "betterstack answers normalized queries (Ket.Obs.Query)"}

  defp distinct(inst, q, table, expr, key, fixed) do
    window = {ns(q.from_ms), ns(q.to_ms)}

    with {:ok, source} <- source(inst),
         sql =
           "SELECT DISTINCT toString(#{expr}) AS v FROM remote(#{source}_#{table}) WHERE #{during(window)} " <>
             "ORDER BY v LIMIT #{@names}",
         {:ok, rows} <- rows(inst, sql) do
      {:ok, %{key => fixed ++ for(%{"v" => v} when v not in [nil, ""] <- rows, do: v)}}
    else
      failure -> Common.query_failed(failure)
    end
  end

  defp severity(q) do
    if levels = Common.levels(q) do
      number = "toInt64OrNull(#{first(@number)})"
      range = "#{number} >= #{q.min_severity || 0} AND #{number} <= #{q.max_severity || 24}"
      named = one_of("lower(#{first(@level)})", levels)
      "((#{range}) OR (isNull(#{number}) AND #{named}))"
    end
  end

  defp asked_labels(r, %{aggregation: nil}), do: Map.put(labels(r), "__name__", r["name"])

  defp asked_labels(r, q) do
    labels = labels(r)
    Map.new(q.by, &{&1, labels[&1] || ""})
  end

  # Better Stack merges one series at a time: series are combined here, as PromQL combines them
  defp combine(rows, agg) do
    rows
    |> Enum.group_by(&Otlp.int(&1["t"]), & &1["v"])
    |> Enum.sort()
    |> Enum.map(fn {t, values} -> [t, values |> Enum.filter(&is_number/1) |> one(agg)] end)
  end

  defp one([], _agg), do: nil
  defp one(values, "min"), do: Enum.min(values)
  defp one(values, "max"), do: Enum.max(values)
  defp one(values, agg) when agg in ["sum", "count"], do: Enum.sum(values)
  defp one(values, _avg), do: Enum.sum(values) / length(values)
end
