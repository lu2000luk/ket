defmodule Ket.Integrations.Obs.Zipkin do
  @moduledoc """
  Kind `zipkin` (21 §3.3–§3.4, #397): the Zipkin v2 API. Pull, backfill and federated traces read
  `GET /api/v2/traces` (`endTs`, `lookback` in milliseconds, `limit` traces), `/api/v2/trace/{id}` and
  `/api/v2/services`, `/api/v2/spans`; export posts Zipkin v2 JSON to `POST /api/v2/spans` (Ket encodes its spans,
  `Ket.Integrations.Obs.Wire.zipkin/1`). Auth: none or basic.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp, Wire}
  alias Ket.Obs.Query

  # traces read by a search that a duration decides (the federated page size)
  @search_max 1000

  @matrix %{
    "push" => Obs.row(["traces"]),
    "pull" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "federated" => Obs.row(["traces"], %{"page_size" => @search_max}),
    "backfill" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "export" => Obs.row(["traces"], %{"format" => "zipkin_v2_json"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Zipkin",
      category: :observability,
      description:
        "Traces pulled, backfilled and searched live from Zipkin; Ket's traces sent as Zipkin v2 spans.",
      docs: "docs/admin/integrations/prometheus-loki-tempo.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema, do: Common.config_schema(__MODULE__, "http://zipkin:9411")

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    case Common.get(inst, "api/v2/services") do
      {:ok, list} when is_list(list) -> {:ok, %{"services" => length(list)}}
      {:ok, _} -> {:error, "the reply is not a Zipkin API result"}
      {:rate_limited, _} -> {:ok, %{"rate_limited" => true}}
      {:error, :not_found} -> {:error, "not found (HTTP 404): check the base URL"}
      {:error, m} -> {:error, m}
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: Common.check(inst, "api/v2/services")

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    endpoint = Obs.base_url(inst, "http://zipkin:9411") <> "/api/v2/spans"

    %{
      "collector" => %{
        "name" => "zipkin",
        "config" => %{"endpoint" => endpoint, "format" => "json"}
      },
      "alloy" => %{
        "component" => "otelcol.exporter.zipkin",
        "body" => "endpoint = #{Jason.encode!(endpoint)}"
      },
      "notes" => ["Zipkin stores traces only; send logs and metrics to Ket directly."]
    }
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def encode(inst, "traces", req) do
    base =
      String.trim_trailing(inst.config["export_endpoint"] || inst.config["base_url"] || "", "/")

    {:ok,
     %{
       method: "POST",
       url: base <> "/api/v2/spans",
       headers: [{"content-type", "application/json"}],
       body: req |> Otlp.spans() |> Wire.zipkin() |> Jason.encode!()
     }}
  end

  def encode(_inst, signal, _req), do: {:error, "zipkin receives traces, not #{signal}"}

  defp window(from, to), do: %{"endTs" => to, "lookback" => max(to - from, 1)}

  defp page(inst, %{from_ms: from, to_ms: to, limit: limit}) do
    case Common.get(inst, "api/v2/traces", Map.put(window(from, to), "limit", limit)) do
      {:ok, traces} when is_list(traces) ->
        spans = traces |> Wire.from_zipkin() |> then(&Common.keep_services(inst, &1))

        {:ok,
         %{
           request: Otlp.request("traces", spans),
           count: length(spans),
           newest_ms: Common.newest_span(spans),
           full: length(traces) >= limit
         }}

      {:ok, _} ->
        {:error, "the reply is not a Zipkin API result"}

      {:error, :not_found} ->
        {:error, "not found (HTTP 404): check the base URL"}

      other ->
        other
    end
  end

  @impl Ket.Integrations.Kind
  def query(inst, %Query.TraceGet{trace_id: id}, _opts) do
    case Common.get(inst, "api/v2/trace/#{id}") do
      {:ok, spans} when is_list(spans) -> spans |> Wire.from_zipkin() |> Common.trace_result()
      {:error, :not_found} -> {:error, "trace not found"}
      {:rate_limited, _} -> {:error, "rate limited (HTTP 429)"}
      {:error, m} -> {:error, m}
      _ -> {:error, "the reply is not a Zipkin API result"}
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    # the API answers newest first and cannot sort by duration: read more when the duration decides
    n = if Common.by_duration?(q), do: @search_max, else: q.limit

    case Common.get(inst, "api/v2/traces", search_params(q, n)) do
      {:ok, traces} when is_list(traces) ->
        found = traces |> Wire.from_zipkin() |> Common.passing(q)
        open? = length(traces) >= n and (q.order == "slowest" or length(found) < q.limit)
        {:ok, %{"traces" => Enum.take(found, q.limit), "partial" => open?}}

      {:rate_limited, _} ->
        {:error, "rate limited (HTTP 429)"}

      {:error, m} when is_binary(m) ->
        {:error, m}

      _ ->
        {:error, "the reply is not a Zipkin API result"}
    end
  end

  def query(inst, %Query.Labels{signal: "traces", name: name}, _opts) do
    case name do
      nil ->
        {:ok, %{"names" => ["service.name", "name"]}}

      "service.name" ->
        values(inst, "api/v2/services", %{})

      "name" ->
        values(inst, "api/v2/spans", %{
          "serviceName" => List.first(inst.config["services"] || []) || ""
        })

      _ ->
        values(inst, "api/v2/autocompleteValues", %{"key" => name})
    end
  end

  def query(_inst, %{__struct__: _} = q, _opts), do: Common.unsupported("zipkin", q)

  def query(_inst, _q, _opts), do: {:error, "zipkin answers normalized queries (Ket.Obs.Query)"}

  defp search_params(q, n) do
    annotation =
      q.attributes
      |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)
      |> then(&if(q.status == "error", do: ["error" | &1], else: &1))
      |> Enum.join(" and ")

    %{
      "serviceName" => q.service,
      "spanName" => q.span_name,
      "annotationQuery" => if(annotation != "", do: annotation),
      "minDuration" => q.min_duration_ms && trunc(q.min_duration_ms * 1000),
      "maxDuration" => q.max_duration_ms && trunc(q.max_duration_ms * 1000),
      "limit" => n
    }
    |> Map.merge(window(q.from_ms, q.to_ms))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp values(inst, path, params) do
    case Common.get(inst, path, params) do
      {:ok, list} when is_list(list) -> {:ok, %{"values" => list}}
      _ -> {:ok, %{"values" => []}}
    end
  end
end
