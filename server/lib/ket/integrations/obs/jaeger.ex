defmodule Ket.Integrations.Obs.Jaeger do
  @moduledoc """
  Kind `jaeger` (21 §3.3–§3.4, #397): the Jaeger query service HTTP API (`/api/services`, `/api/traces`,
  `/api/traces/{id}`, `/api/services/{s}/operations`) for pull, backfill and federated traces; export is OTLP/HTTP
  to the Jaeger v2 collector (`export_endpoint`, `:4318`). Auth: none, or bearer / basic through a reverse proxy.

  Pull and backfill read `/api/traces` per service (the API needs one) in the window, up to `page_size` traces per
  service; a page is full when one service hit it. Spans keep their trace's service filter.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Wire}
  alias Ket.Obs.Query

  # traces read per service by a search that a duration decides (the federated page size)
  @search_max 1500

  @matrix %{
    "push" => Obs.row(["traces"]),
    "pull" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "federated" => Obs.row(["traces"], %{"page_size" => @search_max}),
    "backfill" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "export" => Obs.row(["traces"], %{"format" => "otlp"}),
    "verify" => ["Jaeger v2 also serves /api/v3/traces (OTLP JSON); Ket reads the v1 query API"]
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Jaeger",
      category: :observability,
      description:
        "Traces pulled, backfilled and searched live from Jaeger; Ket's traces sent by OTLP.",
      docs: "docs/admin/integrations/prometheus-loki-tempo.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema, do: Common.config_schema(__MODULE__, "http://jaeger-query:16686")

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case Common.get(inst, "api/services") do
      {:ok, %{"data" => services}} -> {:ok, %{"services" => length(List.wrap(services))}}
      {:ok, _} -> {:error, "the reply is not a Jaeger query API result"}
      {:rate_limited, _} -> {:ok, %{"rate_limited" => true}}
      {:error, :not_found} -> {:error, "not found (HTTP 404): check the base URL"}
      {:error, m} -> {:error, m}
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: Common.check(inst, "api/services")

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    %{
      "collector" => %{
        "name" => "otlphttp/jaeger",
        "config" => %{"endpoint" => export_base(inst, "http://jaeger-collector:4318")}
      },
      "alloy" => %{
        "component" => "otelcol.exporter.otlphttp",
        "body" =>
          "client {\n  endpoint = #{Jason.encode!(export_base(inst, "http://jaeger-collector:4318"))}\n}"
      },
      "notes" => ["Jaeger v2 receives OTLP on :4318 (HTTP) and :4317 (gRPC)."]
    }
  end

  defp export_base(nil, example), do: example
  defp export_base(inst, example), do: inst.config["export_endpoint"] || example

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, "traces", req), do: Common.otlp_wire(inst, "traces", req)
  def encode(_inst, signal, _req), do: {:error, "jaeger receives traces, not #{signal}"}

  defp page(inst, %{from_ms: from, to_ms: to, limit: limit}) do
    q = %{"start" => Common.us(from), "end" => Common.us(to), "limit" => limit}

    with {:ok, services} <- services(inst),
         {:ok, spans, full?} <-
           Enum.reduce_while(services, {:ok, [], false}, &read(inst, q, &1, &2)) do
      spans =
        spans
        |> Enum.uniq_by(&{&1["trace_id"], &1["span_id"]})
        |> then(&Common.keep_services(inst, &1))

      {:ok,
       %{
         request: Otlp.request("traces", spans),
         count: length(spans),
         newest_ms: Common.newest_span(spans),
         full: full?
       }}
    end
  end

  # one service's traces in the window (the API needs a service); full when it hit the limit
  defp read(inst, q, svc, {:ok, acc, full?}) do
    case Common.get(inst, "api/traces", Map.put(q, "service", svc)) do
      {:ok, body} ->
        n = body |> Map.get("data", []) |> List.wrap() |> length()
        {:cont, {:ok, acc ++ Wire.from_jaeger(body), full? or n >= q["limit"]}}

      {:error, :not_found} ->
        {:cont, {:ok, acc, full?}}

      other ->
        {:halt, other}
    end
  end

  defp services(inst) do
    case Common.get(inst, "api/services") do
      {:ok, %{"data" => list}} when is_list(list) ->
        {:ok, Enum.filter(list, &(is_binary(&1) and Obs.service?(inst, &1)))}

      {:ok, _} ->
        {:ok, []}

      other ->
        other
    end
  end

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id}, _opts) do
    case Common.get(inst, "api/traces/#{id}") do
      {:ok, body} -> body |> Wire.from_jaeger() |> Common.trace_result()
      {:error, :not_found} -> {:error, "trace not found"}
      {:rate_limited, _} -> {:error, "rate limited (HTTP 429)"}
      {:error, m} -> {:error, m}
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    svcs = if q.service, do: {:ok, [q.service]}, else: services(inst)

    with {:ok, svcs} <- svcs do
      # the API answers newest first and cannot sort by duration: read more when the duration decides
      n = if Common.by_duration?(q), do: @search_max, else: q.limit
      {spans, failed?, full?} = search(inst, q, n, Enum.take(svcs, 20))
      found = Common.passing(spans, q)
      open? = full? and (q.order == "slowest" or length(found) < q.limit)

      {:ok,
       %{
         "traces" => Enum.take(found, q.limit),
         "partial" => failed? or open? or length(svcs) > 20
       }}
    end
  end

  def query(inst, %Query.Labels{signal: "traces", name: name}, _opts) do
    case name do
      nil ->
        {:ok, %{"names" => ["service.name", "name"]}}

      "service.name" ->
        with {:ok, s} <- services(inst), do: {:ok, %{"values" => s}}

      "name" ->
        case Common.get(inst, "api/operations") do
          {:ok, %{"data" => ops}} ->
            {:ok, %{"values" => ops |> List.wrap() |> Enum.map(&op_name/1) |> Enum.uniq()}}

          _ ->
            {:ok, %{"values" => []}}
        end

      _ ->
        {:ok, %{"values" => []}}
    end
  end

  def query(_inst, %{__struct__: _} = q, _opts), do: Common.unsupported("jaeger", q)

  def query(_inst, _q, _opts), do: {:error, "jaeger answers normalized queries (Ket.Obs.Query)"}

  defp op_name(%{"name" => n}), do: n
  defp op_name(n), do: n

  defp search(inst, q, n, svcs) do
    tag_map = Map.new(q.attributes)
    tag_map = if q.status == "error", do: Map.put(tag_map, "error", "true"), else: tag_map
    tags = if tag_map == %{}, do: nil, else: Jason.encode!(tag_map)

    Enum.reduce(svcs, {[], false, false}, fn svc, {acc, failed?, full?} ->
      params =
        %{
          "service" => svc,
          "operation" => q.span_name,
          "tags" => tags,
          "start" => Common.us(q.from_ms),
          "end" => Common.us(q.to_ms),
          "minDuration" => q.min_duration_ms && "#{trunc(q.min_duration_ms)}ms",
          "maxDuration" => q.max_duration_ms && "#{trunc(q.max_duration_ms)}ms",
          "limit" => n
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      case Common.get(inst, "api/traces", params) do
        {:ok, body} ->
          {acc ++ Wire.from_jaeger(body), failed?,
           full? or length(List.wrap(body["data"])) >= n}

        _ ->
          {acc, true, full?}
      end
    end)
  end
end
