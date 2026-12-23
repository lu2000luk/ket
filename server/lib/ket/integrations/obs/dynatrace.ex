defmodule Ket.Integrations.Obs.Dynatrace do
  @moduledoc """
  Kind `dynatrace` (21 §3.3–§3.4, #399): DQL over Grail
  (`POST https://<env>.apps.dynatrace.com/platform/storage/query/v1/query:execute`, then `query:poll`) with a platform
  token for spans, logs and metrics; `metrics_api: classic` reads metrics from the classic Metrics API v2
  (`GET https://<env>.live.dynatrace.com/api/v2/metrics/query`, an API token), for environments without Grail metrics.
  Export is OTLP protobuf (Dynatrace takes no JSON) to `/api/v2/otlp` with an ingest token of its own.

  A trace id is a value of its own type in Grail: it is compared with `toUid("<hex>")`, a plain text finds nothing.
  Queries read at most `scan_limit_gb` and fetch for at most `timeout_s`; Dynatrace then answers what it found until
  then as SUCCEEDED, with the reason in `metadata.grail.notifications` (`{:cut, rows, message}` here).

  shortcut: OAuth clients are not supported (they need a token exchange with Dynatrace's SSO); a platform token reads
  the same data. Add them when an account may not create platform tokens.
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
  @sample 200
  @execute "platform/storage/query/v1/query:execute"
  @poll "platform/storage/query/v1/query:poll"
  @env ~r/\A[a-z0-9-]{1,63}\z/
  @key ~r/\A[A-Za-z][A-Za-z0-9_.:\-]{0,255}\z/

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => [
      "The classic Metrics API documents its timestamps only as those of data points; Ket reads them as the end of a slot",
      "Only the notification type LIMIT_ADDED is documented: Ket takes a notification that names the scan limit, a fetch timeout or a stopped or incomplete query as a partial result"
    ]
  }

  @span_fields ~w(start_time end_time duration trace.id span.id span.parent_id span.name span.kind span.status_code
    span.status_message span.events span.links service.name dt.service.name trace.state trace.is_sampled
    dt.system.bucket dt.system.table)
  @log_fields ~w(timestamp content loglevel status trace_id span_id trace.id span.id service.name dt.service.name
    severity_number severity_text dt.system.bucket dt.system.table log.source.origin)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Dynatrace",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Dynatrace; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    metrics = %{
      "metric_names" =>
        Saas.list_setting(
          "Pulled metrics",
          "Metric keys, e.g. http.server.request.duration; metric selectors with the classic API"
        ),
      "metric_labels" =>
        Saas.list_setting("Split metrics by", "Dimensions; each value is a series of its own",
          default: ["service.name"],
          maxItems: 10
        )
    }

    Saas.config_schema(
      __MODULE__,
      ["environment"],
      metrics
      |> Saas.metric_properties()
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "environment" =>
          Common.text_setting("Environment ID", "abc12345 of abc12345.apps.dynatrace.com",
            pattern: "^[a-z0-9-]+$",
            maxLength: 63
          ),
        "metrics_api" => Saas.choice("Metrics API", ["grail", "classic"], "grail"),
        "classic_url" =>
          Common.text_setting("Classic API URL", "Managed, or behind a proxy", format: "uri"),
        "scan_limit_gb" => %{
          "type" => "integer",
          "title" => "Scan limit (GB)",
          "minimum" => 1,
          "maximum" => 5000,
          "default" => 500,
          "description" => "What one query may read; Dynatrace bills by bytes scanned"
        },
        "platform_token" =>
          Saas.secret_setting(
            "Platform token",
            "For reading; scopes storage:buckets:read, storage:spans:read, storage:logs:read, storage:metrics:read"
          ),
        "api_token" =>
          Saas.secret_setting("Classic API token", "For the classic Metrics API; metrics.read"),
        "ingest_token" =>
          Saas.secret_setting(
            "Ingest token",
            "For sending Ket's data; openTelemetryTrace.ingest, logs.ingest and metrics.ingest"
          )
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    now = System.system_time(:millisecond)

    inst
    |> dql("fetch spans | limit 1 | fields span.id", {now - 900_000, now}, 1)
    |> Saas.reachable(%{"environment" => inst.config["environment"]})
  end

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    env = (inst && inst.config["environment"]) || "<environment-id>"

    Common.otlp_guide(
      "dynatrace",
      (inst && inst.config["export_endpoint"]) || otlp(env),
      [{"Authorization", "Api-Token <DYNATRACE_API_TOKEN>"}],
      [
        "The token needs openTelemetryTrace.ingest, logs.ingest and metrics.ingest.",
        "Dynatrace takes OTLP over HTTP with protobuf only, and wants delta temporality: add the cumulativetodelta processor to the metrics pipeline."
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
           Saas.secret(inst, "ingest_token", "Dynatrace, Access tokens, with the ingest scopes"),
         {:ok, env} <- environment(inst) do
      # platform tokens (dt0s16) are Bearer tokens, access tokens are not
      scheme = if String.starts_with?(token, "dt0s"), do: "Bearer ", else: "Api-Token "
      Saas.otlp_wire(inst, signal, req, otlp(env), [{"authorization", scheme <> token}])
    end
  end

  defp otlp(env), do: "https://#{env}.live.dynatrace.com/api/v2/otlp"

  # it is part of a host name
  defp environment(inst) do
    env = to_string(inst.config["environment"])

    if env =~ @env,
      do: {:ok, env},
      else: {:error, "environment is not set: the first part of <environment>.apps.dynatrace.com"}
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, mode, %{signal: "metrics"} = req) do
    by = inst.config["metric_labels"] || ["service.name"]

    read =
      if classic?(inst),
        do: &classic(inst, &1, &2),
        else: &timeseries(inst, &1, "avg", [], by, &2)

    Saas.metric_page(inst, mode, req, inst.config["metric_names"] || [], fn name, window ->
      case read.(name, window) do
        # Grail was asked for so many series only
        {:ok, series} when length(series) >= @names -> {:more, points(name, series)}
        answer -> Common.map_rows(answer, &points(name, &1))
      end
    end)
  end

  defp page(inst, _mode, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <- read(inst, signal, services(inst), {from, to}, limit, :asc),
         do: Common.page(inst, signal, items, more?)
  end

  defp points(name, series) do
    for {labels, points} <- series,
        [t, v] <- points,
        is_number(v),
        do: Saas.point(key(name), labels, t, v)
  end

  defp read(inst, signal, conds, window, limit, :longest) do
    with {:ok, rows, more?} <-
           inst
           |> dql(fetch(signal, conds) <> " | sort duration desc", window, limit)
           |> Common.one_page(limit),
         do: {:ok, items(signal, rows), more?}
  end

  defp read(inst, signal, conds, {from, to}, limit, dir) do
    field = if signal == "logs", do: "timestamp", else: "start_time"
    query = "#{fetch(signal, conds)} | sort #{field} #{dir}"
    read = fn window, n -> records(inst, query, window, n) end
    time = &(Common.iso_ns(&1[field]) || 0)
    window = {from * 1_000_000, to * 1_000_000}

    with {:ok, rows, more?} <-
           Common.collect_by_time(limit, @vendor_page, window, dir, time, read),
         do: {:ok, items(signal, rows), more?}
  end

  defp fetch(signal, conds) do
    table = if signal == "logs", do: "logs", else: "spans"
    Enum.join(["fetch #{table}" | Enum.map(conds, &("filter " <> &1))], " | ")
  end

  defp dql(inst, query, {from, to}, limit),
    do: records(inst, query, {from * 1_000_000, to * 1_000_000}, limit)

  # the records of a DQL query over `[from, to)` in ns
  defp records(inst, query, {from, to}, limit) do
    timeout = Obs.timeout_ms(inst)

    json = %{
      "query" => "#{query} | limit #{limit}",
      "defaultTimeframeStart" => Common.ns_iso(from),
      "defaultTimeframeEnd" => Common.ns_iso(to),
      "maxResultRecords" => limit,
      # over the client's own cap, which says to ask for less
      "maxResultBytes" => 10_000_000,
      "requestTimeoutMilliseconds" => min(1000, timeout),
      "fetchTimeoutSeconds" => div(timeout, 1000),
      "defaultScanLimitGbytes" => inst.config["scan_limit_gb"] || 500,
      "includeTypes" => false
    }

    with {:ok, token} <-
           Saas.secret(inst, "platform_token", "reads need one (Dynatrace, Platform tokens)"),
         {:ok, env} <- environment(inst) do
      inst =
        inst
        |> Saas.at("https://#{env}.apps.dynatrace.com")
        |> Saas.as(%{"bearer_token" => token})

      with {:ok, reply} <- Common.request(inst, "POST", @execute, json: json),
           do: finished(inst, reply)
    end
  end

  defp finished(inst, %{"requestToken" => token} = first) when is_binary(token) do
    query = %{"request-token" => token}

    again = fn ->
      with {:ok, reply} <- Common.request(inst, "GET", @poll, query: query), do: state(reply)
    end

    with :pending <- state(first), do: Saas.poll(inst, again)
  end

  # a query that finished at once has no token
  defp finished(_inst, first) do
    with :pending <- state(first), do: {:error, "the reply is not a Grail query result"}
  end

  defp state(%{"state" => "SUCCEEDED", "result" => %{"records" => records} = result}) do
    rows = Enum.reject(List.wrap(records), &is_nil/1)

    case result
         |> get_in(["metadata", "grail", "notifications"])
         |> List.wrap()
         |> Enum.find(&stopped?/1) do
      nil ->
        {:ok, rows}

      n ->
        why = String.slice(to_string(n["message"] || n["notificationType"]), 0, 300)

        {:cut, rows,
         "Dynatrace answered only part of the query (#{why}): raise scan_limit_gb or timeout_s, or read fewer services"}
    end
  end

  defp state(%{"state" => s}) when s in ["RUNNING", "NOT_STARTED"], do: :pending

  defp state(%{"state" => s}),
    do: {:error, "Dynatrace ended the query (#{s}): narrow it, or raise timeout_s"}

  defp state(_), do: :pending

  # others are about the result's own limit, which every query sets, or about its fields
  defp stopped?(n),
    do:
      "#{n["notificationType"]} #{n["message"]}" =~
        ~r/scan.?limit|fetch.?timeout|gigabytes|was stopped|incomplete|partial/i

  # --- DQL ----------------------------------------------------------------------------------------------------------

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: [one_of("service.name", only)]) ++
      if except == [],
        do: [],
        else: ["isNull(service.name) or not #{one_of("service.name", except)}"]
  end

  defp one_of(field, values), do: "in(#{field}, {#{Enum.map_join(values, ", ", &string/1)}})"
  defp string(s), do: ~s(") <> String.replace(s, ["\\", ~s(")], &("\\" <> &1)) <> ~s(")
  defp field(name), do: "`" <> String.replace(name, ["`", "\\"], "") <> "`"
  defp equals(name, value), do: "toString(#{field(name)}) == #{string(value)}"
  defp trace(id), do: "toUid(#{string(id)})"

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items("traces", rows),
    do: rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))

  defp items("logs", rows), do: Enum.map(rows, &log/1)

  defp span(r) do
    start = Common.iso_ns(r["start_time"]) || 0

    {resource, attributes} =
      r |> Map.drop(@span_fields) |> Common.flatten() |> Common.split_resource()

    %{
      "trace_id" => Otlp.hex(r["trace.id"]),
      "span_id" => Otlp.hex(r["span.id"]),
      "parent_span_id" => Otlp.hex(r["span.parent_id"]),
      "name" => r["span.name"],
      "kind" => Otlp.kind_number(r["span.kind"]),
      "status_code" => Map.get(%{"error" => 2, "ok" => 1}, r["span.status_code"], 0),
      "status_message" => r["span.status_message"] || "",
      "service" => service(r),
      "start_ns" => start,
      "end_ns" => Common.iso_ns(r["end_time"]) || start + (Otlp.int(r["duration"]) || 0),
      "attributes" => attributes,
      "resource" => resource,
      "events" => for(%{} = e <- List.wrap(r["span.events"]), do: event(e, start))
    }
  end

  defp event(e, start),
    do: %{
      "time_ns" => Common.iso_ns(e["timestamp"]) || start,
      "name" => e["span_event.name"] || e["name"] || "",
      "attributes" => e |> Map.drop(~w(timestamp span_event.name name)) |> Common.flatten()
    }

  defp log(r) do
    text = to_string(r["severity_text"] || r["loglevel"] || r["status"])

    {resource, attributes} =
      r |> Map.drop(@log_fields) |> Common.flatten() |> Common.split_resource()

    %{
      "time_ns" => Common.iso_ns(r["timestamp"]) || 0,
      "service" => service(r),
      "severity_number" => Otlp.int(r["severity_number"]) || Common.severity_number(text),
      "severity_text" => text,
      "body" => Common.text(r["content"] || ""),
      "trace_id" => Otlp.hex(r["trace_id"] || r["trace.id"]),
      "span_id" => Otlp.hex(r["span_id"] || r["span.id"]),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp service(r), do: r["service.name"] || r["dt.service.name"] || "unknown_service"

  # --- metrics ------------------------------------------------------------------------------------------------------

  defp classic?(inst), do: inst.config["metrics_api"] == "classic"

  # [{labels, [[ts_ms, value]]}] of one metric, one record per series with an array of values
  defp timeseries(inst, name, function, filters, by, {from, to, step}) do
    with :ok <- keys([name | by]) do
      query =
        "timeseries v = #{function}(#{field(name)})" <>
          if(by == [], do: "", else: ", by: {#{Enum.map_join(by, ", ", &field/1)}}") <>
          if(filters == [], do: "", else: ", filter: {#{Enum.join(filters, " and ")}}") <>
          ", interval: #{div(step, 1000)}s"

      inst
      |> dql(query, {from, to}, @names)
      |> Common.map_rows(fn rs -> Enum.map(rs, &series(&1, by, {from, to})) end)
    end
  end

  defp series(r, by, {from, to}) do
    start = div(Common.iso_ns(get_in(r, ["timeframe", "start"])) || from * 1_000_000, 1_000_000)
    step = div(Otlp.int(r["interval"]) || 60_000_000_000, 1_000_000)
    labels = for k <- by, v = r[k], v not in [nil, ""], into: %{}, do: {k, Common.text(v)}

    points =
      for {v, i} <- Enum.with_index(List.wrap(r["v"])),
          t = start + i * step,
          t >= from and t < to,
          do: [t, v]

    {labels, points}
  end

  # the metric key of a classic selector (builtin:host.cpu.usage:splitBy("dt.entity.host"):avg)
  defp key(selector), do: ~r/\A(?:[a-z]+:)?[^:(]+/ |> Regex.run(selector) |> List.first(selector)

  defp keys(names) do
    case Enum.find(names, &(not (&1 =~ @key))) do
      nil -> :ok
      bad -> {:error, "#{inspect(bad)} is not a Dynatrace metric or dimension key"}
    end
  end

  # a metric selector of the classic API; its timestamps are the ends of the slots
  defp classic(inst, selector, {from, to, step}) do
    params = %{
      "metricSelector" => selector,
      "resolution" => "#{div(step, 60_000)}m",
      "from" => from,
      "to" => to
    }

    with :ok <- whole_minutes(step),
         {:ok, reply} <- classic_get(inst, "api/v2/metrics/query", params) do
      {:ok,
       for(
         r <- List.wrap(reply["result"]),
         s <- List.wrap(r["data"]),
         do: {
           Map.new(s["dimensionMap"] || %{}, fn {k, v} -> {k, Common.text(v)} end),
           for(
             {t, v} <- Enum.zip(s["timestamps"] || [], s["values"] || []),
             t = t - step,
             t >= from and t < to,
             do: [t, v]
           )
         }
       )}
    end
  end

  defp whole_minutes(step) when rem(step, 60_000) == 0, do: :ok

  defp whole_minutes(_),
    do: {:error, "the classic Metrics API has steps of whole minutes: set step_s to 60 or more"}

  defp classic_get(inst, path, params) do
    with {:ok, token} <-
           Saas.secret(
             inst,
             "api_token",
             "the classic Metrics API needs one (scope metrics.read)"
           ),
         {:ok, env} <- environment(inst) do
      url = inst.config["classic_url"] || "https://#{env}.live.dynatrace.com"

      put_in(inst.config["base_url"], url)
      |> Saas.as(%{})
      |> Common.request("GET", path,
        query: params,
        headers: %{"authorization" => "Api-Token " <> token}
      )
    end
  end

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    conds = ["trace.id == " <> trace(id)]

    case read(inst, "traces", conds, Common.trace_window(inst, q), 10_000, :asc) do
      {:ok, spans, more?} -> Common.trace_result(spans, more?)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    conds =
      [
        q.service && "service.name == " <> string(q.service),
        q.span_name && "span.name == " <> string(q.span_name),
        q.status && status_is(q.status)
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, fn {k, v} -> equals(k, v) end))

    Common.search_traces(
      q,
      fn n, order ->
        order = if order == :longest, do: :longest, else: :desc
        read(inst, "traces", conds, {q.from_ms, q.to_ms}, n, order)
      end,
      fn ids, from, to, n ->
        Common.whole(ids, @ids, n, fn ids, n ->
          conds = ["in(trace.id, {#{Enum.map_join(ids, ", ", &trace/1)}})"]
          read(inst, "traces", conds, {from, to}, n, :asc)
        end)
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    conds =
      [
        q.services != [] && one_of("service.name", q.services),
        severity(q),
        q.contains && "contains(content, #{string(q.contains)})",
        q.trace_id && "trace_id == " <> string(q.trace_id)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(Enum.map(q.attributes, fn {k, v} -> equals(k, v) end))

    dir = if q.direction == "forward", do: :asc, else: :desc
    # DQL matches with its own pattern language: a regular expression is checked here
    limit = Saas.log_rows(%{q | contains: nil})
    inst |> read("logs", conds, {q.from_ms, q.to_ms}, limit, dir) |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, _opts) do
    window = {q.from_ms, q.to_ms, q.step_s * 1000}

    result =
      with :ok <- keys([q.name]), {:ok, matchers} <- matchers(q.matchers) do
        if classic?(inst),
          do: classic(inst, selector(q), window),
          else: timeseries(inst, q.name, q.aggregation || "avg", matchers, q.by, window)
      end

    case result do
      {:ok, series} -> Saas.series(series, length(series) >= @names)
      {:cut, series, _message} -> Saas.series(series, true)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: "__name__"} = q, _opts) do
    result =
      if classic?(inst) do
        with {:ok, reply} <- classic_get(inst, "api/v2/metrics", %{"pageSize" => 500}),
             do: {:ok, for(m <- List.wrap(reply["metrics"]), do: m["metricId"])}
      else
        inst
        |> dql("metrics | fields metric.key | dedup metric.key", {q.from_ms, q.to_ms}, @names)
        |> Common.map_rows(fn rows -> Enum.map(rows, & &1["metric.key"]) end)
      end

    case Common.rows(result) do
      {:ok, names, cut?} ->
        {:ok, %{"values" => names |> Enum.uniq() |> Enum.sort(), "partial" => cut?}}

      failure ->
        Common.query_failed(failure)
    end
  end

  # the dimensions a pull splits by: Grail lists a metric's dimensions only per series
  def query(inst, %Query.Labels{signal: "metrics", name: nil}, _opts),
    do: {:ok, %{"names" => ["__name__" | inst.config["metric_labels"] || ["service.name"]]}}

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts) do
    name_of = List.first(inst.config["metric_names"] || [])
    window = {q.from_ms, q.to_ms, max(div(q.to_ms - q.from_ms, 60_000), 1) * 60_000}

    with true <- is_binary(name_of) and not classic?(inst),
         {:ok, series, cut?} <-
           inst |> timeseries(name_of, "avg", [], [name], window) |> Common.rows() do
      {:ok, %{"values" => for({%{^name => v}, _} <- series, do: v), "partial" => cut?}}
    else
      false -> {:ok, %{"values" => []}}
      failure -> Common.query_failed(failure)
    end
  end

  # shortcut: attribute names come from the newest 200 records, since DQL lists no fields; read more when a rare one is
  # missed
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

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    dql =
      "#{fetch(signal, ["isNotNull(#{field(name)})"])} | summarize n = count(), by: {v = toString(#{field(name)})} | sort n desc"

    case inst |> dql(dql, {q.from_ms, q.to_ms}, @names) |> Common.rows() do
      {:ok, rows, cut?} ->
        {:ok, %{"values" => for(%{"v" => v} when is_binary(v) <- rows, do: v), "partial" => cut?}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "dynatrace answers normalized queries (Ket.Obs.Query)"}

  defp status_is(s) when s in ["error", "ok"], do: "span.status_code == " <> string(s)

  defp status_is(_unset),
    do: ~s[isNull(span.status_code) or not in(span.status_code, {"error", "ok"})]

  defp severity(q) do
    if levels = Common.levels(q) do
      # OneAgent's logs have no severity number, and their level is upper case
      list = Enum.map_join(levels, ", ", &string/1)

      numbers =
        "severity_number >= #{q.min_severity || 0} and severity_number <= #{q.max_severity || 24}"

      "(#{numbers}) or (isNull(severity_number) and in(lower(coalesce(loglevel, status)), {#{list}}))"
    end
  end

  # filters of a timeseries command
  defp matchers(matchers) do
    cond do
      Enum.any?(matchers, fn {_, op, _} -> op not in ["=", "!="] end) ->
        {:error, "Dynatrace metric filters have no regular expressions: use = or !="}

      bad = Enum.find(matchers, fn {k, _, _} -> not (k =~ @key) end) ->
        {:error, "#{inspect(elem(bad, 0))} is not a Dynatrace dimension key"}

      true ->
        {:ok,
         Enum.map(matchers, fn
           {k, "=", v} -> "#{field(k)} == #{string(v)}"
           # a series without the dimension is another one, too
           {k, "!=", v} -> "(isNull(#{field(k)}) or #{field(k)} != #{string(v)})"
         end)}
    end
  end

  # a classic metric selector; ~ escapes a quote in its strings
  defp selector(q) do
    text = &(~s(") <> String.replace(&1, ["~", ~s(")], fn c -> "~" <> c end) <> ~s("))

    filters =
      Enum.map(q.matchers, fn
        {k, "=", v} -> "eq(#{text.(k)},#{text.(v)})"
        {k, _, v} -> "ne(#{text.(k)},#{text.(v)})"
      end)

    filter = if filters == [], do: "", else: ":filter(and(#{Enum.join(filters, ",")}))"
    split = ":splitBy(#{Enum.map_join(q.by, ",", text)})"
    "#{q.name}#{filter}#{split}:#{q.aggregation || "avg"}"
  end
end
