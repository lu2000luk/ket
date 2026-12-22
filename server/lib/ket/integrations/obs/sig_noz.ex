defmodule Ket.Integrations.Obs.SigNoz do
  @moduledoc """
  Kind `signoz` (21 §3.3–§3.4, #398; SigNoz Cloud and self-hosted): `POST /api/v5/query_range` answers everything: raw
  builder queries for spans and log records (a filter expression, `offset` paging), PromQL for metrics. Traces by id
  are a raw query on `trace_id`. Names come from `/api/v1/fields/keys`, `/api/v1/fields/values` and `/api/v2/metrics`.
  Auth: a service account key in `SigNoz-Api-Key`. Export is OTLP/HTTP to `export_endpoint`: the self-hosted
  collector (`:4318`), or SigNoz Cloud's ingest URL with the `ingestion_key` (`signoz-ingestion-key`).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Prometheus}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @vendor_page 1000
  @range %{"page_size" => 10_000, "max_range_s" => 86_400}
  @names 1000
  # a key SigNoz's filter grammar reads as one token
  @key ~r/\A[A-Za-z_@$][A-Za-z0-9_@$:\/.-]{0,255}\z/

  @matrix %{
    "push" => Obs.row(@all),
    "pull" => Obs.row(@all, @range),
    "federated" => Obs.row(@all, %{"page_size" => 10_000}),
    "backfill" => Obs.row(@all, @range),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "SigNoz",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from SigNoz; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    Common.config_schema(
      __MODULE__,
      "http://signoz:8080",
      Prometheus.config_properties()
      |> Map.delete("export_api")
      |> Map.merge(Common.lookback_property())
      |> Map.merge(%{
        "tenant" => nil,
        "bearer_token" => nil,
        "username" => nil,
        "password" => nil,
        "api_key" =>
          Common.text_setting("API key", "A service account key with the viewer role",
            secret: true
          ),
        "ingestion_key" =>
          Common.text_setting("Ingestion key", "SigNoz Cloud only, for sending data",
            secret: true
          ),
        "export_endpoint" =>
          Common.text_setting(
            "Export endpoint",
            "The collector's OTLP/HTTP URL, or https://ingest.<region>.signoz.cloud",
            format: "uri"
          )
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case ping(inst) do
      {:ok, _} -> {:ok, %{"fields" => "ok"}}
      {:rate_limited, _} -> {:ok, %{"rate_limited" => true}}
      failure -> Common.failed(failure)
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts) do
    case ping(inst) do
      {:ok, _} -> :ok
      {:rate_limited, _} -> :ok
      failure -> Common.failed(failure)
    end
  end

  # /api/v2/healthz answers without a key, so a check reads the field names
  defp ping(inst), do: get(inst, "api/v1/fields/keys", %{"signal" => "traces", "limit" => 1})

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    endpoint =
      (inst && inst.config["export_endpoint"]) || "https://ingest.<region>.signoz.cloud:443"

    headers =
      if endpoint =~ "signoz.cloud",
        do: [{"signoz-ingestion-key", "<SIGNOZ_INGESTION_KEY>"}],
        else: []

    Common.otlp_guide("signoz", endpoint, headers, [
      "Self-hosted SigNoz: use its collector's OTLP/HTTP port (http://<signoz-host>:4318) without the ingestion key."
    ])
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    key = (inst.credentials || %{})["ingestion_key"]
    headers = if key, do: [{"signoz-ingestion-key", key}], else: []

    # the base URL is the query service, which does not receive OTLP
    if inst.config["export_endpoint"],
      do: Common.otlp_wire(inst, signal, req, "", headers: headers, auth: false),
      else:
        {:error,
         "export_endpoint is not set: use the collector's :4318 URL or SigNoz Cloud's ingest URL"}
  end

  # --- client -------------------------------------------------------------------------------------------------------

  defp get(inst, path, query),
    do: inst |> Common.request("GET", path, query: query, headers: key(inst)) |> data()

  defp query_range(inst, type, from, to, query) do
    body = %{
      "schemaVersion" => "v1",
      "start" => from,
      "end" => to,
      "requestType" => type,
      "compositeQuery" => %{"queries" => [query]}
    }

    case inst
         |> Common.request("POST", "api/v5/query_range", json: body, headers: key(inst))
         |> data() do
      {:ok, %{"data" => %{"results" => results}}} -> {:ok, List.first(List.wrap(results)) || %{}}
      {:ok, _} -> {:error, "the reply is not a SigNoz query result"}
      failure -> failure
    end
  end

  defp key(inst) do
    case (inst.credentials || %{})["api_key"] do
      k when is_binary(k) -> %{"SigNoz-Api-Key" => k}
      _ -> %{}
    end
  end

  defp data({:ok, %{"data" => data}}), do: {:ok, data}
  defp data({:ok, _}), do: {:error, "the reply is not a SigNoz API result"}
  defp data(failure), do: failure

  # --- reads --------------------------------------------------------------------------------------------------------

  defp page(inst, %{signal: "metrics"} = req), do: Prometheus.page(inst, req, &promql/2)

  defp page(inst, %{signal: signal, from_ms: from, to_ms: to, limit: limit}) do
    with {:ok, items, more?} <- read(inst, signal, services(inst), {from, to}, limit, "asc"),
         do: Common.page(inst, signal, items, more?)
  end

  defp read(inst, signal, conds, {from, to}, limit, dir) do
    tie = if signal == "traces", do: "span_id", else: "id"
    {key, dir} = order(dir)

    spec = %{
      "name" => "A",
      "signal" => signal,
      "filter" => %{"expression" => Enum.join(conds, " AND ")},
      # a second key keeps rows of the same time in one order across pages
      "order" => for(k <- [key, tie], do: %{"key" => %{"name" => k}, "direction" => dir})
    }

    fetch = fn offset, size ->
      query = %{
        "type" => "builder_query",
        "spec" => Map.merge(spec, %{"limit" => size, "offset" => offset})
      }

      with {:ok, result} <- query_range(inst, "raw", from, to, query) do
        rows = List.wrap(result["rows"])
        {:ok, rows, Common.next_offset(offset, rows, size)}
      end
    end

    with {:ok, rows, more?} <- Common.collect(limit, @vendor_page, 0, fetch),
         do: {:ok, items(signal, rows), more?}
  end

  defp order(:longest), do: {"duration_nano", "desc"}
  defp order(:newest), do: {"timestamp", "desc"}
  defp order(dir), do: {"timestamp", dir}

  # PromQL as the Prometheus matrix `Ket.Integrations.Obs.Prometheus` reads; its times are decimal seconds
  defp promql(inst, %{"query" => promql, "start" => from, "end" => to, "step" => step}) do
    query = %{"type" => "promql", "spec" => %{"name" => "A", "query" => promql, "step" => step}}

    with {:ok, result} <- query_range(inst, "time_series", ms(from), ms(to), query) do
      {:ok,
       for a <- List.wrap(result["aggregations"]), s <- List.wrap(a["series"]) do
         %{
           "metric" =>
             Map.new(List.wrap(s["labels"]), &{&1["key"]["name"], to_string(&1["value"])}),
           "values" => for(v <- List.wrap(s["values"]), do: [v["timestamp"] / 1000, v["value"]])
         }
       end}
    end
  end

  defp ms(secs), do: secs |> String.to_float() |> Kernel.*(1000) |> round()

  defp services(inst) do
    {only, except} = Common.service_lists(inst)

    if(only == [], do: [], else: ["service.name IN (#{strings(only)})"]) ++
      if except == [], do: [], else: ["service.name NOT IN (#{strings(except)})"]
  end

  defp strings(list), do: Enum.map_join(list, ", ", &string/1)
  defp string(s), do: Common.sql_string(s, :backslash)

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp items("traces", rows),
    do: rows |> Enum.map(&span/1) |> Enum.filter(&(&1["trace_id"] && &1["span_id"]))

  defp items("logs", rows), do: Enum.map(rows, &log/1)

  defp span(row) do
    d = row["data"] || %{}
    {resource, attributes} = maps(d)
    start = time(row, d)

    %{
      "trace_id" => Otlp.hex(d["trace_id"]),
      "span_id" => Otlp.hex(d["span_id"]),
      "parent_span_id" => Otlp.hex(d["parent_span_id"]),
      "name" => d["name"],
      "kind" => Otlp.kind_number(d["kind_string"] || d["kind"]),
      "status_code" => status(d),
      "status_message" => d["status_message"],
      "service" => service(resource, d),
      "start_ns" => start,
      "end_ns" => start + (Otlp.int(d["duration_nano"]) || 0),
      "attributes" => attributes,
      "resource" => Map.delete(resource, "service.name"),
      "events" => d["events"] |> objects() |> Enum.map(&event(&1, start)),
      "links" => d["links"] |> objects() |> Enum.flat_map(&link/1)
    }
  end

  defp status(%{"status_code" => c}) when c in [1, 2], do: c
  defp status(%{"has_error" => true}), do: 2
  defp status(_), do: 0

  defp event(e, start),
    do: %{
      "time_ns" => Otlp.int(e["timeUnixNano"]) || start,
      "name" => e["name"] || "",
      "attributes" => e["attributeMap"] || e["attributes"] || %{}
    }

  # SigNoz keeps the parent as a CHILD_OF reference beside the span's links
  defp link(%{"refType" => "CHILD_OF"}), do: []

  defp link(l) do
    case {Otlp.hex(l["traceId"]), Otlp.hex(l["spanId"])} do
      {t, s} when is_binary(t) and is_binary(s) ->
        [%{"trace_id" => t, "span_id" => s, "attributes" => l["attributes"] || %{}}]

      _ ->
        []
    end
  end

  # objects, or their JSON text (one per element, or the whole list) on older versions
  defp objects(l) when is_list(l), do: Enum.flat_map(l, &objects/1)
  defp objects(%{} = m), do: [m]

  defp objects(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, v} when is_list(v) or is_map(v) -> objects(v)
      _ -> []
    end
  end

  defp objects(_), do: []

  defp log(row) do
    d = row["data"] || %{}
    {resource, attributes} = maps(d)
    text = d["severity_text"] || ""

    %{
      "time_ns" => time(row, d),
      "service" => service(resource, d),
      "severity_number" => Otlp.int(d["severity_number"]) || Common.severity_number(text),
      "severity_text" => text,
      "body" => body(d["body"]),
      "trace_id" => Otlp.hex(d["trace_id"]),
      "span_id" => Otlp.hex(d["span_id"]),
      "attributes" => attributes,
      "resource" => Map.delete(resource, "service.name")
    }
  end

  defp body(nil), do: ""
  defp body(s) when is_binary(s), do: s
  defp body(v), do: Jason.encode!(v)

  # one merged map on current versions, a map per value type before
  defp maps(d) do
    {merged(d, ~w(resources_string resource)),
     merged(d, ~w(attributes_string attributes_number attributes_bool attributes))}
  end

  defp merged(d, keys),
    do: Enum.reduce(keys, %{}, &if(is_map(d[&1]), do: Map.merge(&2, d[&1]), else: &2))

  defp service(resource, d),
    do: resource["service.name"] || d["service.name"] || "unknown_service"

  # the row's RFC 3339 time, or the data's (RFC 3339 or nanoseconds)
  defp time(row, d),
    do:
      Common.iso_ns(row["timestamp"]) || Common.iso_ns(d["timestamp"]) || Otlp.int(d["timestamp"]) ||
        0

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id} = q, _opts) do
    conds = ["trace_id = " <> string(id)]

    case read(inst, "traces", conds, Common.trace_window(inst, q), 10_000, "asc") do
      {:ok, spans, _more?} -> Common.trace_result(spans)
      failure -> Common.query_failed(failure)
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    with {:ok, attributes} <- attributes(q.attributes) do
      conds =
        [
          q.service && "service.name = " <> string(q.service),
          q.span_name && "name = " <> string(q.span_name),
          q.status && "status_code = #{%{"unset" => 0, "ok" => 1, "error" => 2}[q.status]}"
        ]
        |> Enum.reject(&is_nil/1)
        |> Kernel.++(attributes)

      Common.search_traces(
        q,
        &read(inst, "traces", conds, {q.from_ms, q.to_ms}, &1, &2),
        fn ids, from, to, n ->
          read(inst, "traces", ["trace_id IN (#{strings(ids)})"], {from, to}, n, "asc")
        end
      )
    end
  end

  def query(inst, %Query.LogSearch{} = q, _opts) do
    with {:ok, attributes} <- attributes(q.attributes) do
      conds =
        [
          q.services != [] && "service.name IN (#{strings(q.services)})",
          q.min_severity && "severity_number >= #{q.min_severity}",
          q.max_severity && "severity_number <= #{q.max_severity}",
          q.contains && "body CONTAINS " <> string(q.contains),
          q.regex && "body REGEXP " <> string(q.regex),
          q.trace_id && "trace_id = " <> string(q.trace_id)
        ]
        |> Enum.filter(&is_binary/1)
        |> Kernel.++(attributes)

      dir = if q.direction == "forward", do: "asc", else: "desc"

      inst
      |> read("logs", conds, {q.from_ms, q.to_ms}, q.limit, dir)
      |> Common.log_result(q)
    end
  end

  def query(inst, %Query.MetricRange{} = q, _opts),
    do: Prometheus.query(inst, q, range: &promql/2, utf8: true)

  def query(inst, %Query.Labels{signal: "metrics", name: "__name__"} = q, _opts) do
    params = %{"start" => q.from_ms, "end" => q.to_ms, "limit" => @names}

    named(get(inst, "api/v2/metrics", params), "values", fn d ->
      Enum.map(List.wrap(d["metrics"]), & &1["metricName"])
    end)
  end

  def query(inst, %Query.Labels{name: nil} = q, _opts),
    do: named(fields(inst, "keys", q, %{}), "names", &Map.keys(&1["keys"] || %{}))

  def query(inst, %Query.Labels{name: name} = q, _opts) do
    named(fields(inst, "values", q, %{"name" => name}), "values", fn d ->
      v = d["values"] || %{}

      Enum.flat_map(~w(stringValues numberValues boolValues), &List.wrap(v[&1]))
      |> Enum.map(&to_string/1)
    end)
  end

  def query(_inst, _q, _opts), do: {:error, "signoz answers normalized queries (Ket.Obs.Query)"}

  defp fields(inst, what, q, extra) do
    params = %{
      "signal" => q.signal,
      "startUnixMilli" => q.from_ms,
      "endUnixMilli" => q.to_ms,
      "limit" => @names
    }

    get(inst, "api/v1/fields/" <> what, Map.merge(params, extra))
  end

  defp named({:ok, data}, key, fun), do: {:ok, %{key => fun.(data)}}
  defp named(failure, _key, _fun), do: Common.query_failed(failure)

  defp attributes(pairs) do
    case Enum.find(pairs, fn {k, _} -> not (k =~ @key) end) do
      nil -> {:ok, Enum.map(pairs, fn {k, v} -> "#{k} = #{string(v)}" end)}
      {k, _} -> {:error, "attribute #{inspect(k)} is not a SigNoz field like http.route"}
    end
  end
end
