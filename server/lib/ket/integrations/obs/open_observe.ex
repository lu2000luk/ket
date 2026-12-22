defmodule Ket.Integrations.Obs.OpenObserve do
  @moduledoc """
  Kind `openobserve` (21 §3.3–§3.4, #398): traces and logs through the search API (`POST /api/{org}/_search?type=…`,
  SQL over the install's streams, times in µs, `from`/`size` paging), metrics through the organization's
  Prometheus-compatible API (`/api/{org}/prometheus`, `Ket.Integrations.Obs.Prometheus`), trace ids through the traces
  stream. Export is OTLP/HTTP to `/api/{org}/v1/{signal}` with the `stream-name` header. Auth: basic (user email and
  password, or a service account's token).

  OpenObserve flattens attribute names when it stores them (`http.route` is the column `http_route`, a resource
  attribute `k8s.pod.name` is `service_k8s_pod_name`), so pulled items carry the flattened names and a query's names
  are flattened the same way (`column/1`).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Prometheus}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  # rows per _search call; a pull page of up to `page_size` items reads several
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @names 1000

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  # columns that are fields of the span or OpenObserve's own, not attributes
  @span_columns ~w(_timestamp trace_id span_id flags span_status span_kind operation_name start_time end_time duration
    reference_parent_trace_id reference_parent_span_id reference_ref_type service_name events links status_code
    status_message)
  @log_columns ~w(_timestamp trace_id span_id severity severity_number body message service_name
    dropped_attributes_count instrumentation_library_name instrumentation_library_version)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "OpenObserve",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from OpenObserve; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    stream = [pattern: "^[A-Za-z0-9_:.-]+$", default: "default", maxLength: 256]

    Common.config_schema(
      __MODULE__,
      "http://openobserve:5080",
      Prometheus.config_properties()
      |> Map.delete("export_api")
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "tenant" => nil,
        "bearer_token" => nil,
        "organization" =>
          Common.text_setting("Organization", "The organization id in OpenObserve's URLs",
            pattern: "^[A-Za-z0-9_-]+$",
            default: "default",
            maxLength: 256
          ),
        "traces_stream" => Common.text_setting("Traces stream", "Read and exported to", stream),
        "logs_stream" => Common.text_setting("Logs stream", "Read and exported to", stream),
        "username" =>
          Common.text_setting("User", "The user's or service account's email", secret: true),
        "password" => Common.text_setting("Password or token", "", secret: true, maxLength: 4096)
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case Common.get(inst, api(inst, "streams"), %{"type" => "traces"}) do
      {:ok, %{"list" => streams}} ->
        {:ok, %{"trace_streams" => streams |> List.wrap() |> Enum.map(& &1["name"])}}

      {:ok, _} ->
        {:error, "the reply is not an OpenObserve API result"}

      {:rate_limited, _} ->
        {:ok, %{"rate_limited" => true}}

      failure ->
        Common.failed(failure)
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: Common.check(inst, api(inst, "streams"), %{"type" => "traces"})

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    base = Common.export_base(inst) || "https://<openobserve-host>"
    org = if inst, do: org(inst), else: "<organization>"

    Common.otlp_guide(
      "openobserve",
      "#{base}/api/#{org}",
      [
        {"Authorization", "Basic <base64 of email:password>"},
        {"stream-name", if(inst, do: stream(inst, "traces"), else: "default")}
      ],
      [
        "OpenObserve appends nothing: the endpoint has no trailing slash and the exporter adds /v1/traces, /v1/logs and /v1/metrics.",
        "stream-name picks the stream of traces and logs; metrics get one stream per metric name."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    headers = if signal == "metrics", do: [], else: [{"stream-name", stream(inst, signal)}]
    Common.otlp_wire(inst, signal, req, "/api/" <> org(inst), headers: headers)
  end

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, %{signal: "metrics"} = req), do: Prometheus.page(prometheus(inst), req)

  defp page(inst, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <- read(inst, signal, services(inst), {from, to}, limit, "ASC"),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, signal, conds, {from_ms, to_ms}, limit, dir) do
    sql = "SELECT * FROM #{ident(stream(inst, signal))}#{where(conds)} ORDER BY "
    range = {Common.us(from_ms), Common.us(to_ms)}

    {start, fetch} =
      if signal == "logs",
        do: {{range, []}, &log_page(inst, sql <> "_timestamp #{dir}", dir, &1, &2)},
        else: {0, &span_page(inst, sql <> span_order(dir), range, &1, &2)}

    with {:ok, rows, more?} <- Common.collect(limit, @vendor_page, start, fetch) do
      {:ok, items(signal, rows), more?}
    end
  end

  # the second key keeps equal rows in one order across pages
  defp span_order(:longest), do: "duration DESC, span_id"
  defp span_order(dir), do: "_timestamp #{dir}, span_id"

  defp span_page(inst, sql, range, offset, size) do
    with {:ok, hits} <- search(inst, "traces", sql, range, offset, size),
         do: {:ok, hits, Common.next_offset(offset, hits, size)}
  end

  # no column of a log row is sure to tell rows of one microsecond apart, so an offset could repeat some and skip
  # others: a page starts again at the last time instead, without the rows of that time already read (`seen`)
  defp log_page(inst, sql, dir, {{from, to} = range, seen}, size) do
    ask = size + length(seen)

    with {:ok, hits} <- search(inst, "logs", sql, range, 0, ask) do
      last = List.last(hits)["_timestamp"]
      next = if dir == "ASC", do: {last, to}, else: {from, last && last + 1}
      full? = length(hits) >= ask
      {:ok, hits -- seen, if(full?, do: {next, Enum.filter(hits, &(&1["_timestamp"] == last))})}
    end
  end

  defp search(inst, signal, sql, {from, to}, offset, size) do
    query = %{
      "sql" => sql,
      "start_time" => from,
      "end_time" => to,
      "from" => offset,
      "size" => size
    }

    opts = [query: %{"type" => signal}, json: %{"query" => query}]

    case Common.request(inst, "POST", api(inst, "_search"), opts) do
      {:ok, %{"hits" => hits}} when is_list(hits) ->
        {:ok, hits}

      {:ok, _} ->
        {:error, "the reply is not an OpenObserve search result"}

      failure ->
        failure
    end
  end

  defp where([]), do: ""
  defp where(conds), do: " WHERE " <> Enum.join(conds, " AND ")

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: ["service_name IN (#{strings(only)})"]) ++
      if except == [], do: [], else: ["service_name NOT IN (#{strings(except)})"]
  end

  defp strings(list), do: Enum.map_join(list, ", ", &Common.sql_string/1)

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items("traces", rows),
    do: rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))

  defp items("logs", rows), do: Enum.map(rows, &log/1)

  defp span(r) do
    {resource, attributes} = attributes(r, @span_columns)
    start = Otlp.int(r["start_time"]) || Common.us(Otlp.int(r["_timestamp"]) || 0)

    %{
      "trace_id" => Otlp.hex(r["trace_id"]),
      "span_id" => Otlp.hex(r["span_id"]),
      "parent_span_id" => Otlp.hex(r["reference_parent_span_id"]),
      "name" => r["operation_name"],
      # stored as the OTLP number in a string
      "kind" => Otlp.kind_number(Otlp.int(r["span_kind"]) || r["span_kind"]),
      "status_code" => Map.get(%{"ERROR" => 2, "OK" => 1}, r["span_status"], 0),
      "status_message" => r["status_message"],
      "service" => r["service_name"] || "unknown_service",
      "start_ns" => start,
      "end_ns" => Otlp.int(r["end_time"]) || start,
      "attributes" => attributes,
      "resource" => resource,
      "events" => r["events"] |> json_list() |> Enum.map(&event(&1, start)),
      "links" => r["links"] |> json_list() |> Enum.flat_map(&link/1)
    }
  end

  defp event(e, start),
    do: %{
      "time_ns" => Otlp.int(e["_timestamp"]) || start,
      "name" => e["name"] || "",
      "attributes" => Map.drop(e, ~w(_timestamp name))
    }

  defp link(%{"context" => %{"traceId" => t, "spanId" => s}} = l) do
    case {Otlp.hex(t), Otlp.hex(s)} do
      {t, s} when is_binary(t) and is_binary(s) ->
        [
          %{
            "trace_id" => t,
            "span_id" => s,
            "attributes" => Map.drop(l, ~w(context droppedAttributesCount))
          }
        ]

      _ ->
        []
    end
  end

  defp link(_), do: []

  # events and links are JSON text in the row
  defp json_list(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, l} when is_list(l) -> Enum.filter(l, &is_map/1)
      _ -> []
    end
  end

  defp json_list(_), do: []

  defp log(r) do
    {resource, attributes} = attributes(r, @log_columns)
    text = r["severity"] || r["level"] || ""

    %{
      "time_ns" => Common.us(Otlp.int(r["_timestamp"]) || 0),
      "service" => r["service_name"] || "unknown_service",
      "severity_number" => Otlp.int(r["severity_number"]) || Common.severity_number(text),
      "severity_text" => to_string(text),
      "body" => body(r["body"] || r["message"] || r["log"]),
      "trace_id" => Otlp.hex(r["trace_id"]),
      "span_id" => Otlp.hex(r["span_id"]),
      "attributes" => attributes,
      "resource" => resource
    }
  end

  defp body(nil), do: ""
  defp body(s) when is_binary(s), do: s
  defp body(v), do: Jason.encode!(v)

  defp attributes(row, columns) do
    {resource, attributes} =
      row
      |> Map.drop(columns)
      |> Enum.reject(fn {k, v} -> v in [nil, ""] or String.starts_with?(k, ["_", "o2_"]) end)
      |> Enum.split_with(fn {k, _} -> String.starts_with?(k, "service_") end)

    {Map.new(resource, fn {"service_" <> k, v} -> {k, v} end), Map.new(attributes)}
  end

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    case read(
           inst,
           "traces",
           [equals("trace_id", id)],
           Common.trace_window(inst, q),
           10_000,
           "ASC"
         ) do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    conds =
      [
        q.service && equals("service_name", q.service),
        q.span_name && equals("operation_name", q.span_name),
        q.status && equals("span_status", String.upcase(q.status))
      ]
      |> Enum.reject(&is_nil/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    Common.search_traces(
      q,
      fn n, order ->
        dir = if order == :longest, do: :longest, else: "DESC"
        read(inst, "traces", conds, {q.from_ms, q.to_ms}, n, dir)
      end,
      fn ids, from, to, n ->
        read(inst, "traces", ["trace_id IN (#{strings(ids)})"], {from, to}, n, "ASC")
      end
    )
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    conds =
      [
        q.services != [] && "service_name IN (#{strings(q.services)})",
        q.min_severity && "severity_number >= #{q.min_severity}",
        q.max_severity && "severity_number <= #{q.max_severity}",
        q.contains && "strpos(body, #{Common.sql_string(q.contains)}) > 0",
        q.regex && "re_match(body, #{Common.sql_string(q.regex)})",
        q.trace_id && equals("trace_id", q.trace_id)
      ]
      |> Enum.filter(&is_binary/1)
      |> Kernel.++(Enum.map(q.attributes, &attribute/1))

    dir = if q.direction == "forward", do: "ASC", else: "DESC"

    inst
    |> read("logs", conds, {q.from_ms, q.to_ms}, q.limit, dir)
    |> Common.log_result(q)
  end

  def query(inst, %Query.MetricRange{} = q, opts),
    do: Prometheus.query(prometheus(inst), %{q | name: Common.underscored(q.name)}, opts)

  def query(inst, %Query.Labels{signal: "metrics"} = q, opts),
    do: Prometheus.query(prometheus(inst), q, opts)

  def query(inst, %Query.Labels{signal: signal, name: nil}, _opts) do
    path = api(inst, "streams/#{stream(inst, signal)}/schema")

    case Common.get(inst, path, %{"type" => signal}) do
      {:ok, %{"schema" => fields}} when is_list(fields) ->
        {:ok, %{"names" => fields |> Enum.map(& &1["name"]) |> Enum.take(@names)}}

      {:ok, _} ->
        {:ok, %{"names" => []}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(inst, %Query.Labels{signal: signal, name: name} = q, _opts) do
    params = %{
      "type" => signal,
      "fields" => column(name),
      "size" => @names,
      "start_time" => Common.us(q.from_ms),
      "end_time" => Common.us(q.to_ms)
    }

    case Common.get(inst, api(inst, "#{stream(inst, signal)}/_values"), params) do
      {:ok, %{"hits" => hits}} ->
        values = for h <- List.wrap(hits), v <- List.wrap(h["values"]), do: v["zo_sql_key"]
        {:ok, %{"values" => Enum.map(values, &to_string/1)}}

      {:ok, _} ->
        {:ok, %{"values" => []}}

      failure ->
        Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "openobserve answers normalized queries (Ket.Obs.Query)"}

  defp equals(column, value), do: "#{column} = #{Common.sql_string(value)}"

  # a column may hold numbers or booleans; attribute values are strings
  defp attribute({k, v}), do: "CAST(#{ident(column(k))} AS VARCHAR) = #{Common.sql_string(v)}"

  @doc "The column OpenObserve stores attribute `name` in (lower case, everything but letters and digits as `_`)."
  def column(name), do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "_")

  defp ident(name), do: ~s(") <> String.replace(name, ~s("), "") <> ~s(")

  # --- settings -----------------------------------------------------------------------------------------------------

  defp org(inst), do: inst.config["organization"] || "default"
  defp stream(inst, "traces"), do: inst.config["traces_stream"] || "default"
  defp stream(inst, _logs), do: inst.config["logs_stream"] || "default"
  defp api(inst, path), do: "api/#{org(inst)}/#{path}"

  defp prometheus(inst),
    do: put_in(inst.config["base_url"], Obs.url(inst, "/api/#{org(inst)}/prometheus"))
end
