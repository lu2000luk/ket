defmodule Ket.Traces.Export do
  @moduledoc """
  On-demand export of one kept request trace (21 §5.1, #401; Op `request_traces.export`).

  `spans/3` turns a `Ket.Traces.Read.get/3` result (the spans as the caller may see them: PII masked without
  `pii:read`, `ket.link.*` of record kinds the caller may not open already stripped) into normalized spans
  (`Ket.Integrations.Obs.Otlp`): service `ket`, the resource attributes `service.instance.id` (the node that kept
  the request), `deployment.environment.name` (the env slug) and `ket.env_id`, and on every span `ket.request_id`
  and, for a span with a link, `ket.link.url` (the dashboard URL of the linked record, `KET_PUBLIC_URL` set), next to
  the OTel span links the recorder set. `customer_spans/4` adds the other spans of the same trace that Ket stores
  (pushed over OTLP, pulled from a vendor or traced by an SDK: the customer's side of the trace), PII masked like
  the request's own spans.

  `encode/2` writes the file of a format: `otlp_json` (an OTLP/JSON `ExportTraceServiceRequest`), `otlp_proto`
  (the same as `http/protobuf`), `zipkin_json` (a Zipkin v2 span list) or `jaeger_json` (a Jaeger query API reply,
  which Jaeger UI opens). `send_to/3` posts the spans to a `telemetry_sink` install of the env in that install's own
  wire format (`Ket.Otel.Export.deliver/3`).

  Seam (#400): the vendor and peer sources of the federation layer (`Ket.Obs.Federation`, `trace_get`) join
  `customer_spans/4`; until then it reads the local store only and says so in its sources.
  """
  alias Ket.Compliance.PII
  alias Ket.Error
  alias Ket.Integrations.Kinds.Otlp, as: OtlpKind
  alias Ket.Integrations.Obs.{Otlp, Wire}
  alias Ket.Otel.Export, as: OtelExport
  alias Ket.Otel.Read, as: OtelRead
  alias Ket.Trace.Links

  @formats ~w(otlp_json otlp_proto zipkin_json jaeger_json)
  @files %{
    "otlp_json" => {"application/json", "otlp.json"},
    "otlp_proto" => {"application/x-protobuf", "otlp.pb"},
    "zipkin_json" => {"application/json", "zipkin.json"},
    "jaeger_json" => {"application/json", "jaeger.json"}
  }
  # the customer's spans may start well before Ket saw the request (a long-running job calling Ket late)
  @window_ms 3_600_000

  @doc "The export formats."
  @spec formats() :: [String.t()]
  def formats, do: @formats

  @doc """
  The normalized spans of a kept request (`Ket.Traces.Read.get/3`'s `%{trace, spans, start_ns}`) in env
  `target.env_id`; `dashboard` is the env's dashboard URL or nil.
  """
  @spec spans(map(), map(), String.t() | nil) :: [map()]
  def spans(%{trace: _tr, spans: [], start_ns: _t0}, _target, _dashboard), do: []

  def spans(%{trace: tr, spans: spans, start_ns: t0}, target, dashboard) do
    resource =
      target.env_id
      |> OtelExport.resource()
      |> Map.merge(%{"ket.env_id" => target.env_id, "service.instance.id" => tr.node})
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    for s <- spans do
      start = t0 + s.start_us * 1000

      %{
        "trace_id" => tr.trace_id,
        "span_id" => s.span_id,
        "parent_span_id" => s.parent_span_id,
        "name" => s.name,
        "kind" => Otlp.kind_number(s.kind),
        "status_code" => if(s.status == "error", do: 2, else: 0),
        "status_message" => s.status_message || "",
        "service" => "ket",
        "start_ns" => start,
        "end_ns" => start + s.duration_us * 1000,
        "attributes" =>
          s.attributes |> Map.put("ket.request_id", tr.request_id) |> link_url(dashboard),
        "resource" => resource,
        "events" =>
          for(
            e <- s.events,
            do: %{
              "time_ns" => t0 + e.offset_us * 1000,
              "name" => e.name,
              "attributes" => e.attributes
            }
          ),
        "links" =>
          for(
            l <- s.links,
            do: %{"trace_id" => l.trace_id, "span_id" => l.span_id, "attributes" => l.attributes}
          )
      }
    end
  end

  defp link_url(%{"ket.link.kind" => kind, "ket.link.id" => id} = attrs, base)
       when is_binary(base) and is_binary(id) do
    case Links.href(kind, id, attrs["ket.link.parent"]) do
      nil -> attrs
      href -> Map.put(attrs, "ket.link.url", base <> href)
    end
  end

  defp link_url(attrs, _base), do: attrs

  @doc """
  The other spans Ket stores of the request's trace (`ket` the request's normalized spans): the customer's spans
  around it, placed on the same clock through the request's root span. `{spans, sources}`; `opts` are the read
  options (`:conn`, `:database`, `:mask_pii`).
  """
  @spec customer_spans(String.t(), map(), [map()], keyword()) :: {[map()], [map()]}
  def customer_spans(_env_id, _tr, [], _opts), do: {[], []}

  def customer_spans(env_id, tr, ket, opts) do
    at = DateTime.to_unix(tr.ts, :millisecond)

    filters = %{
      from: DateTime.from_unix!(max(at - @window_ms, 0), :millisecond),
      to: DateTime.from_unix!(at + @window_ms, :millisecond),
      links: []
    }

    started = System.monotonic_time(:millisecond)

    case OtelRead.trace(env_id, tr.trace_id, filters, opts) do
      {:ok, trace} ->
        mine = MapSet.new(ket, & &1["span_id"])
        base = base_ns(trace, ket, tr.root_span_id)

        spans =
          for s <- trace.spans,
              not MapSet.member?(mine, s.span_id),
              do: customer(tr.trace_id, s, base, opts[:mask_pii] == true)

        {spans, [source("ok", length(spans), started, nil)]}

      {:error, %Error{code: :not_found}} ->
        {[], [source("ok", 0, started, nil)]}

      {:error, %Error{message: msg}} ->
        {[], [source("error", 0, started, msg)]}
    end
  end

  defp source(status, n, started, error),
    do: %{
      name: "local",
      status: status,
      spans: n,
      took_ms: System.monotonic_time(:millisecond) - started,
      error: error
    }

  # the trace's offsets count from its first span; the request's root has an exact start on both sides
  defp base_ns(trace, ket, root_id) do
    root = Enum.find(ket, &(&1["span_id"] == root_id)) || hd(ket)

    case Enum.find(trace.spans, &(&1.span_id == root["span_id"])) do
      %{offset_ns: off} -> root["start_ns"] - off
      nil -> DateTime.to_unix(trace.start, :nanosecond)
    end
  end

  defp customer(trace_id, s, base, mask?) do
    start = base + s.offset_ns
    attrs = if mask?, do: PII.mask(s.attributes), else: s.attributes

    %{
      "trace_id" => trace_id,
      "span_id" => s.span_id,
      "parent_span_id" => s.parent_span_id,
      "name" => s.name,
      "kind" => Otlp.kind_number(s.kind),
      "status_code" => Map.get(%{"ok" => 1, "error" => 2}, s.status, 0),
      "status_message" => masked(s.status_message, mask?),
      "service" => s.service,
      "start_ns" => start,
      "end_ns" => start + s.duration_ns,
      "attributes" => attrs,
      "resource" => s.resource || %{},
      "events" =>
        for(
          e <- s.events,
          do: %{
            "time_ns" => start + e.offset_ns,
            "name" => e.name,
            "attributes" => if(mask?, do: PII.mask(e.attributes), else: e.attributes)
          }
        ),
      "links" =>
        for(
          %{"trace_id" => t, "span_id" => id} = l <- s.links,
          do: %{"trace_id" => t, "span_id" => id, "attributes" => l["attributes"] || %{}}
        )
    }
  end

  defp masked(nil, _mask?), do: ""
  defp masked(text, true), do: PII.mask(text)
  defp masked(text, false), do: text

  @doc "An OTLP/JSON traces export request of normalized spans (scope `ket`)."
  @spec request([map()]) :: map()
  def request(spans), do: Otlp.request("traces", spans, "ket")

  @doc """
  The file of `spans` in `format`: `%{content, content_type, filename}` (`content` binary; `filename` without the
  request id, the caller prefixes it).
  """
  @spec encode(String.t(), [map()]) :: {:ok, map()} | {:error, Error.t()}
  def encode(format, spans) when format in @formats do
    {ctype, name} = Map.fetch!(@files, format)
    {:ok, %{content: body(format, spans), content_type: ctype, filename: name}}
  end

  def encode(format, _spans),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "format #{inspect(format)} is not one of #{Enum.join(@formats, ", ")}"
       )}

  defp body("otlp_json", spans), do: spans |> request() |> Jason.encode!(pretty: true)
  defp body("otlp_proto", spans), do: OtlpKind.protobuf("traces", request(spans))
  defp body("zipkin_json", spans), do: spans |> Wire.zipkin() |> Jason.encode!(pretty: true)
  defp body("jaeger_json", spans), do: spans |> Wire.jaeger() |> Jason.encode!(pretty: true)

  @doc """
  Sends `spans` to the `telemetry_sink` install `integration_id` that resolves in env `env_id`, in its own wire
  format: `{:ok, %{integration_id, name, kind}}`, `not_found` (no such export install in the env) or
  `upstream_error` (the destination refused or stayed unavailable).
  """
  @spec send_to(String.t(), String.t(), [map()]) :: {:ok, map()} | {:error, Error.t()}
  def send_to(env_id, integration_id, spans) do
    case Enum.find(OtelExport.destinations(env_id), &(&1.id == integration_id)) do
      nil ->
        {:error,
         Error.new(
           :not_found,
           "#{integration_id} is not an export destination of this environment"
         )}

      inst ->
        case OtelExport.deliver(inst, "traces", request(spans)) do
          :ok ->
            {:ok, %{integration_id: inst.id, name: inst.name, kind: inst.kind}}

          {:error, msg} ->
            {:error, Error.new(:upstream_error, "#{inst.name} did not take the trace: #{msg}")}
        end
    end
  end
end
