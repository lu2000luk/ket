defmodule Ket.Integrations.Obs.NewRelic do
  @moduledoc """
  Kind `newrelic` (21 §3.3–§3.4, #399), US, EU and FedRAMP: NRQL through NerdGraph (`POST /graphql`, a user key) over
  `Span`, `SpanEvent`, `Log` and `Metric`; export is OTLP protobuf with the license key.

  NRQL returns at most 5,000 rows (`LIMIT MAX`) and has no cursor: rows are read in time order, each page starting at
  the last time of the one before, and a pull whose window holds more than 5,000 rows halves the window
  (`Ket.Integrations.Obs`). Times are in milliseconds, so are the starts of pulled spans. Metrics are
  `average(...) ... TIMESERIES` of the install's `metric_names`, split by `metric_labels`.

  shortcut: `%`, `_`, quotes and backslashes in a searched text match any characters in New Relic (NRQL's LIKE has no
  documented escape) and Ket checks the exact text after; good until such a search reads its 10,000 rows without a hit.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Saas}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @max_rows 5000
  # rows per query of a longer read, so a reply stays under 4 MiB and a page's last tick fits the next one
  @vendor_page 2000
  @range %{"page_size" => @max_rows, "max_range_s" => 86_400}
  @ids 100
  # span events read for a page of spans; a page with more is read again in halves
  @max_events 10_000
  # above the smallest window of `Ket.Integrations.Obs`
  @halved_ms 2000
  @names 1000
  # TIMESERIES returns at most 366 buckets
  @buckets 366
  @functions %{
    "avg" => "average",
    "sum" => "sum",
    "min" => "min",
    "max" => "max",
    "count" => "count"
  }
  @api %{
    "us" => "https://api.newrelic.com",
    "eu" => "https://api.eu.newrelic.com",
    "fedramp" => "https://gov-api.newrelic.com"
  }
  @otlp %{
    "us" => "https://otlp.nr-data.net",
    "eu" => "https://otlp.eu01.nr-data.net",
    "fedramp" => "https://gov-otlp.nr-data.net"
  }

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => @max_rows}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  @span_fields ~w(trace.id id span.id guid traceId parent.id parentId name span.kind duration.ms duration timestamp
    otel.status_code otel.status_description service.name entity.name appName nr.spanEventCount newrelic.source
    otel.library.name otel.library.version otel.scope.name otel.scope.version)
  @log_fields ~w(timestamp message severity.text severity.number level trace.id span.id service.name entity.name
    newrelic.source newrelic.logPattern messageId otel.library.name otel.library.version otel.scope.name
    otel.scope.version)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "New Relic",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from New Relic; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    metrics = %{
      "metric_names" => Saas.list_setting("Pulled metrics", "e.g. http.server.request.duration"),
      "metric_labels" =>
        Saas.list_setting("Split metrics by", "Attributes; each value is a series of its own",
          default: ["service.name"],
          maxItems: 5
        )
    }

    Saas.config_schema(
      __MODULE__,
      [],
      metrics
      |> Saas.metric_properties()
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "region" => Saas.choice("Region", ["us", "eu", "fedramp"], "us"),
        "account_id" =>
          Common.text_setting("Account ID", "For reading", pattern: "^[0-9]+$", maxLength: 20),
        "user_key" => Saas.secret_setting("User key", "For reading (NRAK-...)"),
        "license_key" => Saas.secret_setting("License key", "For sending Ket's data")
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    now = System.system_time(:millisecond)

    inst
    |> nrql("SELECT count(*) AS 'spans' FROM Span#{during({now - 900_000, now})}")
    |> Saas.reachable(%{"account_id" => inst.config["account_id"]})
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
      "newrelic",
      (inst && inst.config["export_endpoint"]) || @otlp[region(inst)],
      [{"api-key", "<NEW_RELIC_LICENSE_KEY>"}],
      [
        "New Relic wants OTLP as protobuf, compressed, in requests under 1 MB: keep a batch processor in the pipelines.",
        "Send metrics with delta temporality: cumulative sums lose their first point after a restart."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, :pull, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, :backfill, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    with {:ok, key} <-
           Saas.secret(inst, "license_key", "New Relic, API keys, type INGEST - LICENSE"),
         do: Saas.otlp_wire(inst, signal, req, @otlp[region(inst)], [{"api-key", key}])
  end

  defp region(%{config: %{"region" => r}}) when is_map_key(@api, r), do: r
  defp region(_), do: "us"

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, mode, %{signal: "metrics"} = req) do
    by = inst.config["metric_labels"] || ["service.name"]

    Saas.metric_page(inst, mode, req, inst.config["metric_names"] || [], fn name, window ->
      with {:ok, rows} <- timeseries(inst, "average", name, [], by, window),
           do: {:ok, for({labels, t, v} <- rows, do: Saas.point(name, labels, t, v))}
    end)
  end

  defp page(inst, _mode, %{signal: "traces", from_ms: from, to_ms: to, limit: limit}) do
    # the runner reads a full page of a longer window again in halves, so its events would be asked for in vain
    read = if to - from > @halved_ms, do: &unless_full/3, else: &with_events/3

    with {:ok, rows, more?} <- rows(inst, "Span", services(inst), {from, to}, limit, :asc),
         {:ok, spans, more?} <- read.(inst, rows, more?),
         do: Common.page(inst, "traces", spans, more?)
  end

  defp page(inst, _mode, %{signal: "logs", from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, rows, more?} <- rows(inst, "Log", services(inst), {from, to}, limit, :asc),
         do: Common.page(inst, "logs", Enum.map(rows, &log/1), more?)
  end

  defp spans(inst, conds, window, limit, order) do
    with {:ok, rows, more?} <- rows(inst, "Span", conds, window, limit, order),
         do: with_events(inst, rows, more?)
  end

  defp unless_full(_inst, rows, true), do: {:ok, for({_, s} <- pairs(rows), do: s), true}
  defp unless_full(inst, rows, false), do: with_events(inst, rows, false)

  defp pairs(rows), do: for(r <- rows, s = span(r), s["trace_id"] && s["span_id"], do: {r, s})

  defp with_events(inst, rows, more?) do
    rows = pairs(rows)
    having = for {r, s} <- rows, (Otlp.int(r["nr.spanEventCount"]) || 0) > 0, do: s

    with {:ok, events, more_events?} <- events(inst, having) do
      events = Enum.group_by(events, &Otlp.hex(&1["span.id"]), &event/1)
      spans = for {_, s} <- rows, do: Map.put(s, "events", events[s["span_id"]] || [])
      {:ok, spans, more? or more_events?}
    end
  end

  # span events are rows of their own; only asked for by the traces of the spans that say they have some
  defp events(_inst, []), do: {:ok, [], false}

  defp events(inst, spans) do
    from = spans |> Enum.map(&div(&1["start_ns"], 1_000_000)) |> Enum.min()
    to = spans |> Enum.map(&div(&1["end_ns"], 1_000_000)) |> Enum.max()

    spans
    |> Enum.map(& &1["trace_id"])
    |> Enum.uniq()
    |> Common.whole(@ids, @max_events, fn ids, n ->
      rows(inst, "SpanEvent", [one_of("trace.id", ids)], {from, to + 1}, n, :asc)
    end)
  end

  defp event(r),
    do: %{
      "time_ns" => ns(r["timestamp"]),
      "name" => r["name"] || "",
      "attributes" =>
        r
        |> Map.drop(
          ~w(name timestamp span.id trace.id newrelic.source otel.dropped_attributes_count)
        )
        |> present()
    }

  defp rows(inst, table, conds, window, limit, :longest) do
    sql = "SELECT * FROM #{table}#{where(conds)}#{during(window)} ORDER BY `duration.ms` DESC"
    size = min(limit, @max_rows)

    case nrql(inst, sql <> " LIMIT #{size}") do
      {:ok, rows} -> {:ok, rows, length(rows) >= size}
      failure -> Common.failed(failure)
    end
  end

  defp rows(inst, table, conds, window, limit, dir) do
    sql = "SELECT * FROM #{table}#{where(conds)}"
    order = " ORDER BY timestamp #{if dir == :asc, do: "ASC", else: "DESC"} LIMIT "
    read = fn window, n -> nrql(inst, sql <> during(window) <> order <> to_string(n)) end
    time = &(Otlp.int(&1["timestamp"]) || 0)
    Common.collect_by_time(limit, @vendor_page, window, dir, time, read, @max_rows)
  end

  # NerdGraph answers a failed query with 200 and `errors`
  defp nrql(inst, nrql) do
    with {:ok, account} <- account(inst),
         {:ok, key} <-
           Saas.secret(inst, "user_key", "reads need one (New Relic, API keys, type USER)") do
      graphql =
        "{ actor { account(id: #{account}) { nrql(query: #{Jason.encode!(nrql)}, " <>
          "timeout: #{div(Obs.timeout_ms(inst), 1000)}) { results } } } }"

      inst
      |> Saas.at(@api[region(inst)])
      |> Common.request("POST", "graphql",
        json: %{"query" => graphql},
        headers: %{"api-key" => key}
      )
      |> results()
    end
  end

  defp account(inst) do
    case to_string(inst.config["account_id"]) do
      "" -> {:error, "account_id is not set: it is in New Relic's URLs and under API keys"}
      id -> {:ok, id}
    end
  end

  defp results(
         {:ok, %{"data" => %{"actor" => %{"account" => %{"nrql" => %{"results" => rows}}}}}}
       )
       when is_list(rows),
       do: {:ok, rows}

  defp results({:ok, %{"errors" => [%{"message" => m} | _]}}),
    do: {:error, "New Relic: " <> String.slice(m, 0, 300)}

  defp results({:ok, _}),
    do: {:error, "the reply is not a NerdGraph result: check account_id and the region"}

  defp results(failure), do: failure

  # --- NRQL ---------------------------------------------------------------------------------------------------------

  defp where([]), do: ""
  defp where(conds), do: " WHERE " <> Enum.join(conds, " AND ")

  # UNTIL is exclusive
  defp during({from, to}), do: " SINCE #{from} UNTIL #{to}"

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: [one_of("service.name", only)]) ++
      if except == [],
        do: [],
        else: ["(`service.name` IS NULL OR `service.name` NOT IN (#{strings(except)}))"]
  end

  defp one_of(name, values), do: "#{ident(name)} IN (#{strings(values)})"
  defp strings(list), do: Enum.map_join(list, ", ", &string/1)
  defp string(s), do: Common.sql_string(s, :backslash)
  defp ident(name), do: "`" <> String.replace(name, "`", "") <> "`"
  defp equals(name, value), do: "#{ident(name)} = #{string(value)}"

  # an attribute may be a number or a boolean; the value asked for is text
  defp attribute({k, v}), do: "string(#{ident(k)}) = #{string(v)}"

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp span(r) do
    start = ns(r["timestamp"])
    {resource, attributes} = r |> Map.drop(@span_fields) |> present() |> Common.split_resource()

    %{
      "trace_id" => Otlp.hex(r["trace.id"] || r["traceId"]),
      "span_id" => Otlp.hex(r["span.id"] || r["id"] || r["guid"]),
      "parent_span_id" => Otlp.hex(r["parent.id"] || r["parentId"]),
      "name" => r["name"],
      "kind" => Otlp.kind_number(r["span.kind"]),
      "status_code" => status(r),
      "status_message" => r["otel.status_description"] || r["error.message"] || "",
      "service" => service(r),
      "start_ns" => start,
      "end_ns" => start + duration(r),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp duration(%{"duration.ms" => ms}) when is_number(ms), do: round(ms * 1_000_000)
  # seconds, on spans of New Relic's own agents
  defp duration(%{"duration" => s}) when is_number(s), do: round(s * 1_000_000_000)
  defp duration(_), do: 0

  defp status(r) do
    case String.upcase(to_string(r["otel.status_code"])) do
      "ERROR" -> 2
      "OK" -> 1
      _ -> if r["error.message"] || r["error.class"], do: 2, else: 0
    end
  end

  defp log(r) do
    text = to_string(r["severity.text"] || r["level"])
    {resource, attributes} = r |> Map.drop(@log_fields) |> present() |> Common.split_resource()

    %{
      "time_ns" => ns(r["timestamp"]),
      "service" => service(r),
      "severity_number" => Otlp.int(r["severity.number"]) || Common.severity_number(text),
      "severity_text" => text,
      "body" => Common.text(r["message"] || ""),
      "trace_id" => Otlp.hex(r["trace.id"]),
      "span_id" => Otlp.hex(r["span.id"]),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp service(r), do: r["service.name"] || r["entity.name"] || r["appName"] || "unknown_service"
  defp ns(ms), do: (Otlp.int(ms) || 0) * 1_000_000
  defp present(map), do: Map.reject(map, fn {_, v} -> v in [nil, ""] end)

  # --- metrics ------------------------------------------------------------------------------------------------------

  # [{labels, bucket start in ms, value}]; a range over 366 buckets takes several queries
  defp timeseries(inst, function, name, conds, by, {from, to, step}) do
    from
    |> Stream.iterate(&(&1 + step * @buckets))
    |> Enum.take_while(&(&1 < to))
    |> Enum.reduce_while({:ok, []}, fn from, {:ok, acc} ->
      window = {from, min(from + step * @buckets, to)}

      sql =
        "SELECT #{function}(#{ident(name)}) AS 'value' FROM Metric" <>
          where([equals("metricName", name) | conds]) <>
          if(by == [], do: "", else: " FACET " <> Enum.map_join(by, ", ", &ident/1)) <>
          " TIMESERIES #{div(step, 1000)} seconds#{during(window)} LIMIT MAX"

      case nrql(inst, sql) do
        {:ok, rows} -> {:cont, {:ok, for(r <- rows, p = bucket(r, by), do: p) ++ acc}}
        failure -> {:halt, failure}
      end
    end)
  end

  # `facet` is one value or a list, in the order of FACET
  defp bucket(%{"value" => v, "beginTimeSeconds" => t} = r, by) when is_number(v) do
    labels =
      for {k, v} <- Enum.zip(by, List.wrap(r["facet"])),
          v not in [nil, ""],
          into: %{},
          do: {k, Common.text(v)}

    {labels, round(t * 1000), v}
  end

  # a step without data
  defp bucket(_row, _by), do: nil

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    window = Common.trace_window(inst, q)

    case spans(inst, [equals("trace.id", id)], window, 10_000, :asc) do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    conds =
      [
        q.service && equals("service.name", q.service),
        q.span_name && equals("name", q.span_name),
        q.status && status_is(q.status)
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    Common.search_traces(
      q,
      fn n, order ->
        order = if order == :longest, do: :longest, else: :desc
        summed(inst, conds, {q.from_ms, q.to_ms}, n, order)
      end,
      fn ids, from, to, n ->
        Common.whole(ids, @ids, n, &summed(inst, [one_of("trace.id", &1)], {from, to}, &2, :asc))
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    conds =
      [
        q.services != [] && one_of("service.name", q.services),
        severity(q),
        q.contains && "message LIKE #{like(q.contains)}",
        q.regex && regex(q.regex),
        q.trace_id && equals("trace.id", q.trace_id)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    dir = if q.direction == "forward", do: :asc, else: :desc

    with {:ok, rows, more?} <-
           rows(inst, "Log", conds, {q.from_ms, q.to_ms}, Saas.log_rows(q), dir) do
      {:ok, Enum.map(rows, &log/1), more?}
    end
    |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, _opts) do
    function = @functions[q.aggregation || "avg"]
    conds = Enum.map(q.matchers, fn {k, op, v} -> matcher(ident(k), op, v) end)
    window = {q.from_ms, q.to_ms, q.step_s * 1000}

    case timeseries(inst, function, q.name, conds, q.by, window) do
      {:ok, rows} ->
        rows
        |> Enum.group_by(&elem(&1, 0), fn {_, t, v} -> [t, v] end)
        |> Enum.map(fn {labels, points} -> {labels, Enum.sort(points)} end)
        |> Saas.series()

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: nil} = q, _opts) do
    case nrql(inst, "SELECT keyset() FROM #{table(signal)}#{during({q.from_ms, q.to_ms})}") do
      {:ok, rows} ->
        # one row per attribute, or one row with every name
        names = for r <- rows, n <- List.wrap(r["key"] || r["allKeys"]), is_binary(n), do: n
        first = if signal == "metrics", do: ["__name__"], else: []
        {:ok, %{"names" => first ++ Enum.sort(names)}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    name = if name == "__name__", do: "metricName", else: name

    sql =
      "SELECT uniques(#{ident(name)}, #{@names}) AS 'values' FROM #{table(signal)}" <>
        during({q.from_ms, q.to_ms})

    case nrql(inst, sql) do
      {:ok, rows} ->
        values = for r <- rows, v <- List.wrap(r["values"]), v != nil, do: Common.text(v)
        {:ok, %{"values" => Enum.sort(values)}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "newrelic answers normalized queries (Ket.Obs.Query)"}

  # a search answer has no span events, so none are read
  defp summed(inst, conds, window, n, order) do
    with {:ok, rows, more?} <- rows(inst, "Span", conds, window, n, order),
         do:
           {:ok, rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"])),
            more?}
  end

  defp table("traces"), do: "Span"
  defp table("logs"), do: "Log"
  defp table(_metrics), do: "Metric"

  defp status_is("error"), do: "`otel.status_code` IN ('ERROR', 'Error')"
  defp status_is("ok"), do: "`otel.status_code` IN ('OK', 'Ok')"

  defp status_is(_unset),
    do: "(`otel.status_code` IS NULL OR `otel.status_code` IN ('UNSET', 'Unset'))"

  # logs of other shippers than OpenTelemetry have a level name only
  defp severity(q) do
    if levels = Common.levels(q) do
      numbers =
        "`severity.number` >= #{q.min_severity || 0} AND `severity.number` <= #{q.max_severity || 24}"

      "((#{numbers}) OR (`severity.number` IS NULL AND lower(`level`) IN (#{strings(levels)})))"
    end
  end

  defp like(text), do: "'%" <> String.replace(text, ["%", "_", "\\", "'"], "%") <> "%'"

  # RLIKE matches the whole value; a raw string has no way to hold a quote, so such a pattern is checked here only
  defp regex(pattern),
    do:
      if(String.contains?(pattern, "'"), do: nil, else: "message RLIKE r'(?s).*(?:#{pattern}).*'")

  # PromQL matchers are anchored, as RLIKE is
  defp matcher(name, "=~", v), do: "#{name} RLIKE #{raw(v)}"
  defp matcher(name, "!~", v), do: "#{name} NOT RLIKE #{raw(v)}"
  defp matcher(name, op, v), do: "string(#{name}) #{op} #{string(v)}"
  # a quote becomes "any character"
  defp raw(v), do: "r'" <> String.replace(v, "'", ".") <> "'"
end
