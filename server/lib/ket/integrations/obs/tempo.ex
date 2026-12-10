defmodule Ket.Integrations.Obs.Tempo do
  @moduledoc """
  The observability side of kind `tempo` (21 §3.3–§3.4, #397; the kind module is
  `Ket.Integrations.Kinds.DataSources.Tempo`): pull and backfill search the window with TraceQL (`{}`, or the
  install's services) through `/api/search` and read each trace with `/api/v2/traces/{id}` (`/api/traces/{id}` on
  older Tempo, base64 ids fixed by `Ket.Integrations.Obs.Otlp.fix/1`); federated queries build TraceQL from the
  normalized query (`traceql/1`) and use `/api/v2/search/tags` and `/api/v2/search/tag/{tag}/values`; export is
  OTLP/HTTP to the distributor (`export_endpoint`, `:4318`).
  """
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{Common, Otlp}
  alias Ket.Obs.Query

  @tag ~r/\A[A-Za-z0-9_.\-:]{1,256}\z/

  @matrix %{
    "push" => Obs.row(["traces"]),
    "pull" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "federated" => Obs.row(["traces"], %{"page_size" => 100}),
    "backfill" => Obs.row(["traces"], %{"page_size" => 100, "max_range_s" => 86_400}),
    "export" => Obs.row(["traces"], %{"format" => "otlp"}),
    "verify" => ["TraceQL metrics (/api/metrics/query_range) are not used for pulls"]
  }

  def matrix, do: @matrix

  def push_guide(inst, _opts) do
    endpoint = (inst && inst.config["export_endpoint"]) || "http://tempo-distributor:4318"

    %{
      "collector" => %{"name" => "otlphttp/tempo", "config" => %{"endpoint" => endpoint}},
      "alloy" => %{
        "component" => "otelcol.exporter.otlphttp",
        "body" => "client {\n  endpoint = #{Jason.encode!(endpoint)}\n}"
      },
      "notes" => [
        "Grafana Cloud Traces takes the stack's OTLP gateway with basic auth (instance id and token)."
      ]
    }
  end

  def page(inst, %{from_ms: from, to_ms: to, limit: limit}) do
    q = %{
      "q" => selector(inst),
      "start" => div(from, 1000),
      "end" => div(to + 999, 1000),
      "limit" => limit
    }

    with {:ok, body} <- search(inst, q),
         ids = Enum.map(List.wrap(body["traces"]), & &1["traceID"]),
         {:ok, spans} <- traces(inst, ids) do
      spans = Common.keep_services(inst, spans)

      {:ok,
       %{
         request: Otlp.request("traces", spans),
         count: length(spans),
         newest_ms: Common.newest_span(spans),
         full: length(ids) >= limit
       }}
    end
  end

  defp search(inst, q) do
    case Common.get(inst, "api/search", q) do
      {:ok, %{} = body} -> {:ok, body}
      {:ok, _} -> {:error, "the reply is not a Tempo API result"}
      {:error, :not_found} -> {:error, "not found (HTTP 404): check the base URL"}
      other -> other
    end
  end

  defp selector(inst) do
    case inst.config["services"] || [] do
      [] ->
        "{}"

      svcs ->
        "{ resource.service.name =~ #{Common.quote_string(Common.re2_alternation(svcs))} }"
    end
  end

  defp traces(inst, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case trace(inst, id) do
        {:ok, spans} -> {:cont, {:ok, acc ++ spans}}
        {:error, :not_found} -> {:cont, {:ok, acc}}
        other -> {:halt, other}
      end
    end)
  end

  defp trace(inst, id) when is_binary(id) do
    id = id |> String.downcase() |> String.pad_leading(32, "0")

    if id =~ ~r/\A[0-9a-f]{32}\z/ do
      case Common.get(inst, "api/v2/traces/#{id}") do
        {:error, :not_found} -> legacy(inst, id)
        {:ok, body} -> {:ok, body |> Otlp.fix() |> Otlp.spans()}
        other -> other
      end
    else
      {:error, :not_found}
    end
  end

  defp trace(_inst, _id), do: {:error, :not_found}

  defp legacy(inst, id) do
    case Common.get(inst, "api/traces/#{id}") do
      {:ok, body} -> {:ok, body |> Otlp.fix() |> Otlp.spans()}
      other -> other
    end
  end

  def encode(inst, "traces", req), do: Common.otlp_wire(inst, "traces", req)
  def encode(_inst, signal, _req), do: {:error, "tempo receives traces, not #{signal}"}

  # --- normalized queries -------------------------------------------------------------------------------------------

  def query(inst, %Query.TraceGet{trace_id: id}, _opts) do
    case trace(inst, id) do
      {:ok, spans} -> Common.trace_result(spans)
      {:error, :not_found} -> {:error, "trace not found"}
      {:rate_limited, _} -> {:error, "rate limited (HTTP 429)"}
      {:error, m} -> {:error, m}
    end
  end

  def query(inst, %Query.TraceSearch{} = q, _opts) do
    case Enum.find(q.attributes, fn {k, _} -> not (k =~ @tag) end) do
      nil -> trace_search(inst, q)
      {k, _} -> {:error, "attribute #{inspect(k)} is not a Tempo tag like http.status_code"}
    end
  end

  def query(inst, %Query.Labels{signal: "traces", name: nil}, _opts) do
    case Common.get(inst, "api/v2/search/tags") do
      {:ok, %{"scopes" => scopes}} ->
        names = for s <- List.wrap(scopes), t <- List.wrap(s["tags"]), do: scoped(s["name"], t)
        {:ok, %{"names" => Enum.uniq(names)}}

      _ ->
        {:ok, %{"names" => []}}
    end
  end

  def query(inst, %Query.Labels{signal: "traces", name: name}, _opts) do
    if name =~ @tag do
      case Common.get(inst, "api/v2/search/tag/#{name}/values") do
        {:ok, %{"tagValues" => vs}} ->
          {:ok, %{"values" => Enum.map(List.wrap(vs), & &1["value"])}}

        _ ->
          {:ok, %{"values" => []}}
      end
    else
      {:error, "name must be a Tempo tag like resource.service.name"}
    end
  end

  def query(_inst, q, _opts), do: Common.unsupported("tempo", q)

  defp trace_search(inst, q) do
    params = %{
      "q" => traceql(q),
      "start" => div(q.from_ms, 1000),
      "end" => div(q.to_ms + 999, 1000),
      "limit" => min(q.limit, 100)
    }

    case search(inst, params) do
      {:ok, body} ->
        traces =
          for t <- List.wrap(body["traces"]) do
            start = Otlp.int(t["startTimeUnixNano"]) || 0
            n = get_in(t, ["spanSet", "matched"]) || 0

            %{
              "trace_id" => String.pad_leading(String.downcase(t["traceID"] || ""), 32, "0"),
              "root_service" => t["rootServiceName"],
              "root_name" => t["rootTraceName"],
              "start_ms" => div(start, 1_000_000),
              "duration_ms" => t["durationMs"] || 0,
              "span_count" => n,
              "error_count" => 0
            }
          end

        {:ok, %{"traces" => traces, "partial" => q.limit > 100}}

      {:rate_limited, _} ->
        {:error, "rate limited (HTTP 429)"}

      {:error, m} ->
        {:error, m}
    end
  end

  defp scoped(scope, tag) when scope in ["resource", "span", "event", "link", "instrumentation"],
    do: scope <> "." <> tag

  defp scoped(_scope, tag), do: tag

  @doc "The TraceQL of a `trace_search` (string values quoted, never pasted)."
  @spec traceql(Query.TraceSearch.t()) :: String.t()
  def traceql(%Query.TraceSearch{} = q) do
    conds =
      [
        q.service && "resource.service.name = #{Common.quote_string(q.service)}",
        q.span_name && "name = #{Common.quote_string(q.span_name)}",
        q.status && "status = #{q.status}",
        q.min_duration_ms && "duration >= #{trunc(q.min_duration_ms)}ms",
        q.max_duration_ms && "duration <= #{trunc(q.max_duration_ms)}ms"
      ] ++
        for {k, v} <- q.attributes, k =~ @tag, do: ".#{k} = #{Common.quote_string(v)}"

    case Enum.reject(conds, &is_nil/1) do
      [] -> "{}"
      cs -> "{ " <> Enum.join(cs, " && ") <> " }"
    end
  end
end
