defmodule Ket.Integrations.Obs.Datadog do
  @moduledoc """
  Kind `datadog` (21 §3.3–§3.4, #399), every site. Reads need an API key and an application key: spans with
  `POST /api/v2/spans/events/search` and logs with `POST /api/v2/logs/events/search` (cursor paging), metrics with
  `POST /api/v2/query/timeseries` for the install's `metric_queries`. Export needs the API key only: traces as OTLP/JSON
  to `otlp.<site>`, logs to the v2 log intake, metrics as v2 series.

  Datadog has no trace-by-id API that is generally available, so a trace is a span search on `trace_id`, which takes the
  hexadecimal id of a 128-bit trace or the decimal low half. A span's name is its resource name (what OTLP span names
  become); the operation name is the attribute `operation_name`. Spans cannot be sorted by duration, so the longest ones
  are found with a duration threshold from Datadog's own percentiles.

  shortcut: text search is Datadog's full-text search (whole words, any case) and Ket checks the exact text after, so a
  part of a word finds nothing. Upgrade when Datadog's log search gets a substring filter.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Saas}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @sites ~w(datadoghq.com us3.datadoghq.com us5.datadoghq.com datadoghq.eu ap1.datadoghq.com ap2.datadoghq.com
    uk1.datadoghq.com ddog-gov.com us2.ddog-gov.com)
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400, "retention_days" => 15}
  # queries per timeseries request, trace ids per search
  @queries 10
  @ids 50
  @sample 200
  @names 1000
  @percentiles [{"pc75", 0.25}, {"pc90", 0.1}, {"pc95", 0.05}, {"pc98", 0.02}, {"pc99", 0.01}]
  # fields a search names without @
  @reserved ~w(env host service status operation_name resource_name trace_id span_id parent_id version source)
  @statuses ~w(trace debug info notice warn error critical)
  @metric ~r/\A[A-Za-z][A-Za-z0-9_.]{0,199}\z/
  @tag_key ~r/\A[A-Za-z][\w.\-\/]{0,199}\z/u
  @tag_value ~r/\A[\w.\-\/:]{1,200}\z/u

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, Map.delete(@range, "retention_days")),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp_logs_v2_series_v2"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Datadog",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from Datadog; Ket's data sent to it.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    queries = %{
      "metric_queries" =>
        Saas.list_setting("Pulled metrics", "e.g. avg:system.cpu.user{*} by {service,host}")
    }

    Saas.config_schema(
      __MODULE__,
      ["api_key"],
      queries
      |> Saas.metric_properties()
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "site" => Saas.choice("Site", @sites, "datadoghq.com"),
        "api_key" => Saas.secret_setting("API key", "Organization settings, API keys"),
        "application_key" =>
          Saas.secret_setting(
            "Application key",
            "For reading; scopes apm_read, logs_read_data, timeseries_query and metrics_read"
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
    |> search("traces", "*", {now - 900_000, now}, "-timestamp", nil, 1)
    |> Saas.reachable(%{"site" => site(inst)})
  end

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    site = if inst, do: site(inst), else: "<DD_SITE>"

    %{
      "collector" => %{
        "name" => "datadog",
        "config" => %{"api" => %{"site" => site, "key" => "<DD_API_KEY>"}}
      },
      "alloy" => %{
        "component" => "otelcol.exporter.datadog",
        "body" => "api {\n  site    = #{Jason.encode!(site)}\n  api_key = \"<DD_API_KEY>\"\n}"
      },
      "notes" => [
        "The datadog exporter is in the Collector's contrib distribution (otelcol-contrib).",
        "For APM statistics add the datadog connector between the traces and metrics pipelines, before any sampling.",
        "Services that use the Datadog Agent can send OTLP to it instead: its otlp_config receiver listens on :4318."
      ]
    }
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, :pull, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, :backfill, req)

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, mode, %{signal: "metrics"} = req) do
    queries = Enum.chunk_every(inst.config["metric_queries"] || [], @queries)
    Saas.metric_page(inst, mode, req, queries, &points(inst, &1, &2))
  end

  defp page(inst, _mode, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <-
           read(inst, signal, services(inst), {from, to}, limit, "timestamp"),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, signal, terms, window, limit, sort) do
    query = if terms == [], do: "*", else: Enum.join(terms, " ")
    fetch = &search(inst, signal, query, window, sort, &1, &2)

    with {:ok, rows, more?} <- Common.collect(limit, @vendor_page, nil, fetch),
         do: {:ok, items(signal, rows), more?}
  end

  # both searches take the same body, the spans one wrapped as a JSON:API document
  defp search(inst, signal, query, {from, to}, sort, cursor, size) do
    page = if cursor, do: %{"limit" => size, "cursor" => cursor}, else: %{"limit" => size}

    body = %{
      # both ends count
      "filter" => %{"query" => query, "from" => to_string(from), "to" => to_string(to - 1)},
      "sort" => sort,
      "page" => page
    }

    case request(inst, "POST", "api/v2/#{path(signal)}/events/search", json: body(signal, body)) do
      {:ok, %{"data" => rows} = reply} when is_list(rows) ->
        case cut(reply["meta"]) do
          nil -> {:ok, rows, get_in(reply, ["meta", "page", "after"])}
          message -> {:cut, rows, message}
        end

      {:ok, _} ->
        {:error, "the reply is not a Datadog search result: check the site"}

      failure ->
        failure
    end
  end

  # a search that timed out, or lacks results of a part of the store, is a 200
  defp cut(%{"status" => "timeout"}), do: cut_message("its search timed out")

  defp cut(%{"warnings" => [w | _]}),
    do: cut_message(String.slice(Common.text(w["detail"] || w["title"] || w), 0, 300))

  defp cut(_meta), do: nil

  defp cut_message(why),
    do:
      "Datadog answered only part of the search (#{why}): read fewer services (services, exclude_services) or a shorter time"

  defp path("traces"), do: "spans"
  defp path(signal), do: signal

  defp body("traces", body),
    do: %{"data" => %{"type" => "search_request", "attributes" => body}}

  defp body(_logs, body), do: body

  defp request(inst, method, path, opts) do
    with {:ok, api} <- api_key(inst),
         {:ok, app} <-
           Saas.secret(
             inst,
             "application_key",
             "reads need one (Datadog, Organization settings, Application keys)"
           ) do
      headers = %{"dd-api-key" => api, "dd-application-key" => app}

      inst
      |> Saas.at("https://api." <> site(inst))
      |> Common.request(method, path, Keyword.put(opts, :headers, headers))
    end
  end

  defp api_key(inst),
    do: Saas.secret(inst, "api_key", "Datadog, Organization settings, API keys")

  defp site(inst), do: inst.config["site"] || "datadoghq.com"

  # --- search terms -------------------------------------------------------------------------------------------------

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: [any("service", only)]) ++
      if except == [], do: [], else: ["-" <> any("service", except)]
  end

  defp any(field, values), do: "#{field}:(#{Enum.map_join(values, " OR ", &phrase/1)})"
  defp term(field, value), do: "#{field}:#{phrase(value)}"
  defp phrase(s), do: ~s(") <> String.replace(s, ["\\", ~s(")], &("\\" <> &1)) <> ~s(")

  defp attribute({k, v}), do: term(field(k), v)
  defp field("service.name"), do: "service"
  defp field(k) when k in ["deployment.environment", "deployment.environment.name"], do: "env"
  defp field(k), do: if(k in @reserved, do: k, else: "@" <> k)

  # a 128-bit id in hexadecimal, a 64-bit one (or the low half of one) in decimal
  defp traces(ids), do: "trace_id:(#{Enum.map_join(ids, " OR ", &"#{&1} OR #{low(&1)}")})"

  defp low(hex) do
    {n, ""} = hex |> String.slice(-16, 16) |> Integer.parse(16)
    n
  end

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items("traces", rows),
    do: rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))

  defp items("logs", rows), do: Enum.map(rows, &log/1)

  defp span(%{"attributes" => a}) do
    start = Common.iso_ns(a["start_timestamp"]) || 0
    custom = Map.merge(object(a["attributes"]), object(a["custom"]))
    {events, custom} = Map.pop(custom, "events")
    flat = Common.flatten(custom)

    %{
      "trace_id" => id(a["trace_id"], 32),
      "span_id" => id(a["span_id"], 16),
      "parent_span_id" => id(a["parent_id"], 16),
      "name" => a["resource_name"] || a["operation_name"],
      "kind" => Otlp.kind_number(flat["span.kind"]),
      "status_code" => status(a["status"], flat["otel.status_code"]),
      "status_message" => text(flat["error.message"] || flat["otel.status_description"]),
      "service" => a["service"] || "unknown_service",
      "start_ns" => start,
      "end_ns" => finish(start, a["end_timestamp"], flat["duration"]),
      "attributes" =>
        flat
        |> Map.drop(~w(duration span.kind otel.status_code otel.status_description))
        |> put("operation_name", a["operation_name"]),
      "resource" => resource(a, "deployment.environment"),
      "events" => events(events, start)
    }
  end

  # end_timestamp has milliseconds, the duration nanoseconds
  defp finish(start, stop, duration) do
    stop = Common.iso_ns(stop)

    if is_number(duration) and (stop == nil or abs(start + duration - stop) < 2_000_000),
      do: start + round(duration),
      else: max(stop || start, start)
  end

  defp status("error", _otel), do: 2
  defp status(_ok, otel) when otel in ["Ok", "OK", "STATUS_CODE_OK"], do: 1
  defp status(_status, _otel), do: 0

  # the Agent and the OTLP intake keep span events as a JSON list
  defp events(json, start) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} -> events(list, start)
      _ -> []
    end
  end

  defp events(list, start) when is_list(list),
    do:
      for(
        %{"name" => name} = e <- list,
        do: %{
          "time_ns" => Otlp.int(e["time_unix_nano"]) || start,
          "name" => name,
          "attributes" => object(e["attributes"])
        }
      )

  defp events(_, _start), do: []

  defp log(%{"attributes" => a}) do
    flat = a["attributes"] |> object() |> Common.flatten()

    %{
      "time_ns" => Otlp.int(flat["otel.timestamp"]) || Common.iso_ns(a["timestamp"]) || 0,
      "service" => a["service"] || "unknown_service",
      "severity_number" =>
        Otlp.int(flat["otel.severity_number"]) || Common.severity_number(level(a["status"])),
      "severity_text" => text(flat["otel.severity_text"] || a["status"]),
      "body" => text(a["message"]),
      "trace_id" => flat |> correlated("trace_id") |> id(32),
      "span_id" => flat |> correlated("span_id") |> id(16),
      "attributes" =>
        Map.reject(flat, fn {k, _} ->
          k in ~w(trace_id span_id) or String.starts_with?(k, ["otel.", "dd."])
        end),
      "resource" => resource(a, "deployment.environment")
    }
  end

  defp correlated(flat, key),
    do: Enum.find_value(["otel." <> key, "dd." <> key, key], &flat[&1])

  # Datadog's own names for the rest
  defp level("ok"), do: "info"
  defp level(l) when l in ["emergency", "alert"], do: "critical"
  defp level(l), do: l

  # tags are "key:value" texts; the environment is a tag of a log and a field of a span
  defp resource(a, env) do
    tags =
      for t <- List.wrap(a["tags"]),
          is_binary(t),
          [k, v] <- [String.split(t, ":", parts: 2)],
          k not in ["service", "host"],
          into: %{},
          do: {if(k == "env", do: env, else: k), v}

    tags |> put(env, a["env"]) |> put("host.name", a["host"])
  end

  defp put(map, _key, v) when v in [nil, ""], do: map
  defp put(map, key, v), do: Map.put(map, key, v)

  defp object(%{} = m), do: m
  defp object(_), do: %{}

  defp text(nil), do: ""
  defp text(v), do: Common.text(v)

  # decimal digits are a 64-bit id, anything else hexadecimal; "0" is no parent
  defp id(v, width) when is_integer(v), do: id(to_string(v), width)
  defp id(v, _width) when v in [nil, "", "0"], do: nil

  defp id(v, width) when is_binary(v) do
    decimal = byte_size(v) <= 20 && Otlp.int(v)

    cond do
      byte_size(v) == 32 -> Otlp.hex(v)
      is_integer(decimal) -> hex(decimal, width)
      v =~ ~r/\A[0-9a-fA-F]{1,16}\z/ -> v |> String.downcase() |> String.pad_leading(width, "0")
      true -> nil
    end
  end

  defp id(_v, _width), do: nil

  defp hex(n, width),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")

  # --- metrics ------------------------------------------------------------------------------------------------------

  defp points(inst, queries, window) do
    with {:ok, series} <- timeseries(inst, queries, window) do
      {:ok,
       for(
         {i, tags, points} <- series,
         name = queries |> Enum.at(i) |> metric_name(),
         labels = labels(tags),
         [t, v] <- points,
         is_number(v),
         do: Saas.point(name, labels, t, v)
       )}
    end
  end

  # avg:system.cpu.user{*} by {host}; functions around it are left out of the name
  defp metric_name(query) do
    case Regex.run(~r/([A-Za-z][A-Za-z0-9_.]*)\s*\{/, query) do
      [_, name] -> name
      _ -> query
    end
  end

  # [{index of the query, group tags, [[ts_ms, value]]}]
  defp timeseries(inst, queries, {from, to, step}) do
    named = queries |> Enum.with_index() |> Enum.map(fn {q, i} -> {"q#{i}", q} end)

    attributes = %{
      "from" => from,
      "to" => to,
      "interval" => step,
      "queries" =>
        for({n, q} <- named, do: %{"data_source" => "metrics", "name" => n, "query" => q}),
      "formulas" => for({n, _} <- named, do: %{"formula" => n})
    }

    json = %{"data" => %{"type" => "timeseries_request", "attributes" => attributes}}

    case request(inst, "POST", "api/v2/query/timeseries", json: json) do
      {:ok, %{"errors" => e}} when is_binary(e) and e != "" ->
        {:error, "Datadog: " <> String.slice(e, 0, 300)}

      {:ok, %{"data" => %{"attributes" => %{"times" => _} = a}}} ->
        series = Enum.zip(List.wrap(a["series"]), List.wrap(a["values"]))
        {:ok, for({s, values} <- series, do: series(s, values, a["times"], from, to))}

      {:ok, _} ->
        {:error, "the reply is not a Datadog timeseries"}

      failure ->
        failure
    end
  end

  # the interval is a hint and the last step may start at `to`
  defp series(s, values, times, from, to) do
    points = for {t, v} <- Enum.zip(times, values), t >= from and t < to, do: [t, v]
    {s["query_index"] || 0, List.wrap(s["group_tags"]), points}
  end

  defp labels(tags) do
    for t <- tags, is_binary(t), [k, v] <- [String.split(t, ":", parts: 2)], into: %{}, do: {k, v}
  end

  @doc "The Datadog metric query of a `metric_range`: names, tag keys and values are checked, since it quotes none."
  @spec metric_query(Query.MetricRange.t()) :: {:ok, String.t()} | {:error, String.t()}
  def metric_query(%Query.MetricRange{} = q) do
    keys = q.by ++ Enum.map(q.matchers, &elem(&1, 0))

    cond do
      not (q.name =~ @metric) ->
        {:error, "name must be a Datadog metric name like system.cpu.user"}

      bad = Enum.find(keys, &(not (&1 =~ @tag_key))) ->
        {:error, "#{inspect(bad)} is not a Datadog tag key"}

      Enum.any?(q.matchers, fn {_, op, _} -> op not in ["=", "!="] end) ->
        {:error, "Datadog metric queries have no regular expressions: use = or !="}

      bad = Enum.find(q.matchers, fn {_, _, v} -> not (v =~ @tag_value) end) ->
        {:error, "#{inspect(elem(bad, 2))} is not a Datadog tag value"}

      true ->
        {:ok, "#{q.aggregation || "avg"}:#{q.name}{#{scope(q.matchers)}}#{split(q.by)}"}
    end
  end

  defp scope([]), do: "*"

  defp scope(matchers),
    do: Enum.map_join(matchers, ",", fn {k, op, v} -> "#{negate(op)}#{tag(k)}:#{v}" end)

  defp negate("!="), do: "!"
  defp negate("="), do: ""

  defp split([]), do: ""
  defp split(by), do: " by {#{Enum.map_join(by, ",", &tag/1)}}"

  defp tag("service.name"), do: "service"
  defp tag(k), do: k

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    case read(inst, "traces", [traces([id])], Common.trace_window(inst, q), 10_000, "timestamp") do
      {:ok, spans, more?} -> Common.trace_result(spans, more?)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    terms =
      [
        q.service && term("service", q.service),
        q.span_name && term("resource_name", q.span_name),
        # Datadog knows error and ok, which is also what an unset status is stored as
        q.status && term("status", if(q.status == "error", do: "error", else: "ok"))
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    window = {q.from_ms, q.to_ms}

    Common.search_traces(
      q,
      fn
        n, :newest -> read(inst, "traces", terms, window, n, "-timestamp")
        n, :longest -> longest(inst, terms, window, n)
      end,
      fn ids, from, to, n ->
        Common.whole(ids, @ids, n, fn ids, n ->
          read(inst, "traces", [traces(ids)], {from, to}, n, "timestamp")
        end)
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    levels = Common.levels(q)

    terms =
      [
        q.services != [] && any("service", q.services),
        levels && any("status", statuses(levels)),
        q.trace_id && traces([q.trace_id]),
        q.contains && phrase(q.contains)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    sort = if q.direction == "forward", do: "timestamp", else: "-timestamp"

    inst
    |> read("logs", terms, {q.from_ms, q.to_ms}, Saas.log_rows(q), sort)
    |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, _opts) do
    with {:ok, query} <- metric_query(q),
         {:ok, series} <- timeseries(inst, [query], {q.from_ms, q.to_ms, q.step_s * 1000}) do
      names = Map.new(q.by, &{tag(&1), &1})

      series
      |> Enum.map(fn {_, tags, points} ->
        {Map.new(labels(tags), fn {k, v} -> {names[k] || k, v} end), points}
      end)
      |> Saas.series()
    else
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name} = q, _opts)
      when name in [nil, "__name__"] do
    # the list of metrics that reported since from_ms; what tags they have is one request per metric
    window = min(max(div(System.system_time(:millisecond) - q.from_ms, 1000), 3600), 2_592_000)
    params = %{"window[seconds]" => window}

    with nil <- name && metric_names(inst, params),
         {:ok, tags} <- tags(inst) do
      {:ok, %{"names" => ["__name__" | tags |> Map.keys() |> Enum.sort()]}}
    else
      {:ok, names} -> {:ok, %{"values" => Enum.take(names, @names)}}
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: "metrics", name: name}, _opts) do
    case tags(inst) do
      {:ok, tags} -> {:ok, %{"values" => tags |> Map.get(tag(name), []) |> Enum.take(@names)}}
      failure -> Common.query_failed(failure)
    end
  end

  # shortcut: attribute names come from the newest 200 items, since Datadog lists no facets by API; read more when a
  # rare attribute is missed
  def query(inst, %Query.Labels{signal: signal, name: nil} = q, _opts) do
    case read(inst, signal, [], {q.from_ms, q.to_ms}, @sample, "-timestamp") do
      {:ok, items, _more?} ->
        names = items |> Enum.flat_map(&Map.keys(&1["attributes"])) |> Enum.uniq() |> Enum.sort()
        {:ok, %{"names" => ["service.name" | names]}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    group = [%{"facet" => field(name), "limit" => @names}]
    count = [%{"aggregation" => "count"}]

    case aggregate(inst, signal, "*", {q.from_ms, q.to_ms}, count, group) do
      {:ok, buckets} ->
        values = for {by, _} <- buckets, {_, v} <- by, v not in [nil, ""], do: Common.text(v)
        {:ok, %{"values" => Enum.sort(values)}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "datadog answers normalized queries (Ket.Obs.Query)"}

  defp statuses(levels) do
    own = %{"critical" => ~w(alert emergency), "info" => ["ok"]}
    for l <- @statuses, l in levels, status <- [l | own[l] || []], do: status
  end

  # Datadog sorts by time only: the lowest percentile above which at most `n` spans lie is the threshold
  defp longest(inst, terms, window, n) do
    query = if terms == [], do: "*", else: Enum.join(terms, " ")

    compute = [
      %{"aggregation" => "count"}
      | for({p, _} <- @percentiles, do: %{"aggregation" => p, "metric" => "@duration"})
    ]

    with {:ok, buckets} <- aggregate(inst, "traces", query, window, compute, []) do
      computes = with [{_, c} | _] <- buckets, do: c
      threshold = threshold(computes, n)
      terms = if threshold, do: terms ++ ["@duration:>#{threshold}"], else: terms
      read(inst, "traces", terms, window, n, "-timestamp")
    end
  end

  defp threshold(%{"c0" => count} = computes, n) when is_number(count) do
    ps = Enum.with_index(@percentiles, fn {_, above}, i -> {above, computes["c#{i + 1}"]} end)
    {_, value} = Enum.find(ps, List.last(ps), fn {above, _} -> count * above <= n end)
    if is_number(value), do: trunc(value)
  end

  defp threshold(_computes, _n), do: nil

  # [{by, computes}] of an aggregation of spans or logs
  defp aggregate(inst, signal, query, {from, to}, compute, group_by) do
    filter = %{"query" => query, "from" => to_string(from), "to" => to_string(to - 1)}
    attributes = %{"filter" => filter, "compute" => compute, "group_by" => group_by}

    json =
      if signal == "traces",
        do: %{"data" => %{"type" => "aggregate_request", "attributes" => attributes}},
        else: attributes

    case request(inst, "POST", "api/v2/#{path(signal)}/analytics/aggregate", json: json) do
      {:ok, %{"data" => %{"buckets" => list}}} -> {:ok, buckets(list, "computes")}
      {:ok, %{"data" => list}} when is_list(list) -> {:ok, buckets(list, "compute")}
      {:ok, _} -> {:ok, []}
      failure -> failure
    end
  end

  defp buckets(list, key) do
    for b <- list, a = b["attributes"] || b, do: {a["by"] || %{}, a[key] || %{}}
  end

  defp metric_names(inst, params) do
    case request(inst, "GET", "api/v2/metrics", query: params) do
      {:ok, %{"data" => list}} when is_list(list) ->
        {:ok, list |> Enum.map(& &1["id"]) |> Enum.uniq()}

      {:ok, _} ->
        {:ok, []}

      failure ->
        failure
    end
  end

  # the tags of the first five pulled metrics
  defp tags(inst) do
    names =
      (inst.config["metric_queries"] || [])
      |> Enum.map(&metric_name/1)
      |> Enum.uniq()
      |> Enum.take(5)

    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, acc} ->
      case request(inst, "GET", "api/v2/metrics/#{name}/all-tags", []) do
        {:ok, reply} ->
          {:cont, {:ok, Map.merge(acc, tag_values(reply), fn _, a, b -> Enum.uniq(a ++ b) end)}}

        {:error, :not_found} ->
          {:cont, {:ok, acc}}

        failure ->
          {:halt, failure}
      end
    end)
  end

  defp tag_values(reply) do
    tags = List.wrap(get_in(reply, ["data", "attributes", "tags"]))
    pairs = for t <- tags, [k, v] <- [String.split(t, ":", parts: 2)], do: {k, v}
    Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))
  end

  # --- export -------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    with {:ok, key} <- api_key(inst), do: encode(inst, signal, req, {"dd-api-key", key})
  end

  # without compute_stats Datadog shows the spans but no APM request counts or latencies
  defp encode(inst, "traces", req, key) do
    headers = [key, {"compute_stats", "true"}]
    Saas.otlp_wire(inst, "traces", req, "https://otlp." <> site(inst), headers, protobuf: false)
  end

  defp encode(inst, "logs", req, key) do
    wire(inst, "https://http-intake.logs." <> site(inst), "/api/v2/logs", key, logs_v2(req))
  end

  defp encode(inst, "metrics", req, key),
    do: wire(inst, "https://api." <> site(inst), "/api/v2/series", key, series_v2(req))

  defp wire(inst, base, path, key, body) do
    base = String.trim_trailing(inst.config["export_endpoint"] || base, "/")

    {:ok,
     %{
       method: "POST",
       url: base <> path,
       headers: [{"content-type", "application/json"}, key],
       body: Jason.encode!(body),
       auth: false
     }}
  end

  @doc "An OTLP/JSON logs request as Datadog's v2 log intake takes it (a list of entries)."
  def logs_v2(req) do
    for l <- Otlp.logs(req) do
      l["attributes"]
      |> Map.merge(%{
        "ddsource" => "ket",
        "ddtags" => tags_text(l["resource"]),
        "service" => l["service"],
        "message" => l["body"],
        "status" => level_name(l),
        # the date attribute Datadog reads by itself, in ms
        "timestamp" => div(l["time_ns"], 1_000_000)
      })
      |> put("hostname", l["resource"]["host.name"])
      |> put("dd.trace_id", l["trace_id"])
      |> put("dd.span_id", l["span_id"] && to_string(low(l["span_id"])))
    end
  end

  defp level_name(%{"severity_text" => "", "severity_number" => n}),
    do:
      Enum.at(
        ~w(info trace debug info warn error critical),
        if(n > 0, do: div(n - 1, 4) + 1, else: 0)
      )

  defp level_name(l), do: l["severity_text"]

  @doc """
  An OTLP/JSON metrics request as Datadog v2 series: delta values as counts (type 1) with their interval, the rest as
  gauges (type 3); histograms and summaries as `<name>.count`, `.sum`, `.min` and `.max` (`Otlp.measures/1`).
  """
  def series_v2(req) do
    series =
      for {{name, service, labels, unit, delta?, interval}, points} <-
            req
            |> Otlp.measures()
            |> Enum.group_by(
              &{&1["name"], &1["service"], &1["labels"], &1["unit"], &1["delta"],
               &1["interval_s"]}
            )
            |> Enum.sort() do
        %{
          "metric" => name,
          "type" => if(delta?, do: 1, else: 3),
          "points" =>
            for(p <- points, do: %{"timestamp" => div(p["ts_ms"], 1000), "value" => p["value"]}),
          "tags" => ["service:#{service}" | for({k, v} <- Enum.sort(labels), do: "#{k}:#{v}")]
        }
        # "1" is OpenTelemetry's dimensionless unit, which Datadog does not know
        |> put("unit", if(unit != "1", do: unit))
        |> put("interval", interval)
      end

    %{"series" => series}
  end

  defp tags_text(resource) do
    resource
    |> Enum.sort()
    |> Enum.map_join(",", fn
      {"deployment.environment", v} -> "env:#{Common.text(v)}"
      {k, v} -> "#{k}:#{Common.text(v)}"
    end)
  end
end
