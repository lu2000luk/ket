defmodule Ket.Otel.Export.Build do
  @moduledoc """
  Ket's records as OTLP/JSON spans and log records for the per-env export (12 §6.3, `Ket.Otel.Export`):

  - a script invocation (`Ket.Scripts.Observe` row) → span `ket.script <slug> <hook>` (kind internal; status error for
    `error`, `timeout`, `killed`, `effect_rejected`) with a child span `ket.bridge <op>` per bridge call when the
    install keeps `bridge_spans`; its log lines → log records on that span;
  - an AI proxy request (`Ket.AI.Observe` row) → span `<gen_ai.operation.name> <model>` (kind client) with the GenAI
    semantic-convention attributes of `@semconv`, plus Ket's (alias, route, cache reads, cost); prompt and
    completion content only for requests stored with bodies and installs with `ai_content`;
  - a kept request trace (`Ket.Traces.Store`, 13 §14) → its spans as recorded (the request's trace id, Ket's span
    ids and parents), the `ket.link.*` attributes plus `ket.link.url` (the dashboard URL of the linked record) and
    the OTel span links to the linked records' own spans (`span_ref/3`);
  - a crash occurrence → an `ERROR` (or `FATAL`) log record with `exception.*` attributes, on the crash's trace.

  Ids: a span joins the caller's trace when Ket knows it (the ambient `traceparent` of the invocation, the AI
  request's inbound `traceparent`, the crash's `contexts.trace.trace_id`); otherwise the trace id is derived from the
  record's id, so an invocation's spans and its late logs share a trace. Every item is `%{env_id, trace_id, error,
  json}`: `trace_id` (16 bytes) drives ratio sampling, `error` keeps it regardless.
  """

  alias Ket.Trace.{Edge, Links}

  # the GenAI conventions are still in development: the schema version Ket's attribute names follow
  @semconv "https://opentelemetry.io/schemas/1.37.0"
  @failed ~w(error timeout killed effect_rejected)
  @severity %{
    "debug" => {5, "DEBUG"},
    "info" => {9, "INFO"},
    "warn" => {13, "WARN"},
    "error" => {17, "ERROR"}
  }
  @max_content 16_384
  @max_attr 4096

  @doc "The semantic-conventions schema URL the exported spans follow."
  @spec semconv() :: String.t()
  def semconv, do: @semconv

  @doc """
  The spans of a script invocation `row` with its bridge `spans` (`resp["spans"]`); `parent` is the ambient
  `{trace_hex, span_hex}` or nil. Only `bridge?` adds the bridge children; the client span `ket.external_hook` of a
  hook sent to an external tool (12 §5.3) is always there.
  """
  @spec script_spans(map(), [map()], {String.t(), String.t()} | nil, boolean()) :: [map()]
  def script_spans(row, spans, parent, bridge?) do
    {trace, parent_span} = script_trace(row.inv_id, parent)
    span_id = id8("inv:" <> to_string(row.inv_id))
    end_ns = DateTime.to_unix(row.ts, :nanosecond)
    start_ns = end_ns - row.wall_us * 1000
    error? = row.status in @failed

    main = %{
      "traceId" => hex(trace),
      "spanId" => hex(span_id),
      "parentSpanId" => parent_span,
      "name" => "ket.script #{row.script} #{row.hook}",
      "kind" => 1,
      "startTimeUnixNano" => Integer.to_string(start_ns),
      "endTimeUnixNano" => Integer.to_string(end_ns),
      "attributes" =>
        attrs([
          {"ket.hook", row.hook},
          {"ket.hook.class", row.hook_class},
          {"ket.script", row.script},
          {"ket.script.id", row.script_id},
          {"ket.script.version_id", row.version_id},
          {"ket.deployment.id", row.deployment_id},
          {"ket.script.runtime", row.runtime},
          {"ket.invocation.id", row.inv_id},
          {"ket.invocation.status", row.status},
          {"ket.invocation.attempt", row.attempt},
          {"ket.invocation.cold", row.cold},
          {"ket.bridge.calls", row.bridge_calls},
          {"ket.effects", row.effects},
          {"ket.trigger.id", row.trigger_id},
          {"ket.request_id", row.request_id},
          {"user.id", row.user_id},
          {"error.type", if(error?, do: blank(row.error_name, row.status))}
        ]),
      "status" => status(error?, row.error_message)
    }

    children =
      spans
      |> Enum.filter(&is_map/1)
      |> Enum.with_index()
      |> Enum.filter(fn {s, _} -> bridge? or s["kind"] == "external" end)
      |> Enum.map(fn {s, i} -> child_span(s, i, row, trace, span_id, start_ns) end)

    for json <- [main | children],
        do: %{env_id: row.env_id, trace_id: trace, error: error?, json: json}
  end

  defp child_span(s, i, row, trace, parent, start_ns) do
    at = start_ns + int(s["start_offset_us"]) * 1000
    failed? = s["status"] not in [nil, "ok"]

    {name, attributes} =
      if s["kind"] == "external",
        do:
          {s["name"],
           Enum.to_list(s["attributes"]) ++ [{"error.type", if(failed?, do: s["status"])}]},
        else:
          {"ket.bridge #{s["op"]}",
           [{"ket.bridge.op", s["op"]}, {"ket.bridge.status", s["status"]}]}

    %{
      "traceId" => hex(trace),
      "spanId" => hex(id8("inv:#{row.inv_id}:#{i}")),
      "parentSpanId" => hex(parent),
      "name" => name,
      "kind" => 3,
      "startTimeUnixNano" => Integer.to_string(at),
      "endTimeUnixNano" => Integer.to_string(at + int(s["dur_us"]) * 1000),
      "attributes" => attrs(attributes ++ [{"ket.script", row.script}]),
      "status" => status(failed?, "")
    }
  end

  @doc """
  The log records of an invocation's `logs` (`Ket.Scripts.Observe` log rows; the `bridge spans` lines are skipped),
  on the invocation's span. `parent` as in `script_spans/4`.
  """
  @spec script_logs([map()], {String.t(), String.t()} | nil) :: [map()]
  def script_logs(logs, parent) do
    for l <- logs, l.message != "bridge spans" do
      {trace, _} = script_trace(l.inv_id, parent)
      {num, text} = Map.get(@severity, l.level, {9, "INFO"})

      %{
        env_id: l.env_id,
        trace_id: trace,
        error: l.level == "error",
        json: %{
          "timeUnixNano" => Integer.to_string(l.ts * 1_000_000),
          "observedTimeUnixNano" => Integer.to_string(System.os_time(:nanosecond)),
          "severityNumber" => num,
          "severityText" => text,
          "body" => %{"stringValue" => l.message},
          "attributes" =>
            attrs([
              {"ket.script", l.script},
              {"ket.hook", l.hook},
              {"ket.invocation.id", l.inv_id},
              {"ket.log.seq", l.seq}
              | log_attrs(l.attrs)
            ]),
          "traceId" => hex(trace),
          "spanId" => hex(id8("inv:" <> to_string(l.inv_id)))
        }
      }
    end
  end

  # the invocation's own trace, else one derived from its id (the late logs land on the same trace)
  defp script_trace(inv_id, {trace_hex, span_hex}) do
    case Base.decode16(trace_hex, case: :mixed) do
      {:ok, <<_::128>> = t} -> {t, span_hex}
      _ -> script_trace(inv_id, nil)
    end
  end

  defp script_trace(inv_id, nil), do: {id16("inv:" <> to_string(inv_id)), ""}

  defp log_attrs(""), do: []

  defp log_attrs(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> for {k, v} <- Enum.take(m, 64), do: {"ket.log." <> k, v}
      _ -> []
    end
  end

  defp log_attrs(_), do: []

  @doc """
  The span of an AI proxy request `row` (`Ket.AI.Observe`); `bodies` are what the writer stores (nil below `full`),
  included only when `content?`.
  """
  @spec ai_span(map(), map() | nil, boolean()) :: map()
  def ai_span(row, bodies, content?) do
    {trace, parent} =
      case Base.decode16(row.trace_id || "", case: :mixed) do
        {:ok, <<_::128>> = t} -> {t, String.downcase(row.span_id || "")}
        _ -> {id16("ai:" <> row.request_id), ""}
      end

    start_ns = DateTime.to_unix(row.ts, :nanosecond)
    error? = row.status != "ok" or row.http_status >= 400
    op = operation(row.model_kind)
    model = blank(row.model, row.upstream_model)

    content =
      if content? and bodies,
        do: [
          {"gen_ai.input.messages", input_messages(bodies.request)},
          {"gen_ai.output.messages", clip(bodies.response, @max_content)}
        ],
        else: []

    json = %{
      "traceId" => hex(trace),
      "spanId" => hex(id8("ai:" <> row.request_id)),
      "parentSpanId" => parent,
      "name" => String.trim("#{op} #{model}"),
      "kind" => 3,
      "startTimeUnixNano" => Integer.to_string(start_ns),
      "endTimeUnixNano" => Integer.to_string(start_ns + row.latency_ms * 1_000_000),
      "attributes" =>
        attrs(
          [
            {"gen_ai.operation.name", op},
            {"gen_ai.provider.name", row.provider_slug},
            {"gen_ai.request.model", row.model},
            {"gen_ai.response.model", row.upstream_model},
            {"gen_ai.usage.input_tokens", row.input},
            {"gen_ai.usage.output_tokens", row.output},
            {"gen_ai.response.finish_reasons", finish(row.finish_reason)},
            {"gen_ai.conversation.id", row.conversation_id},
            {"http.response.status_code", row.http_status},
            {"error.type", if(error?, do: blank(row.error, row.status))},
            {"user.id", row.user_id},
            {"ket.ai.request_id", row.request_id},
            {"ket.ai.alias", row.alias},
            {"ket.ai.route_reason", row.route_reason},
            {"ket.ai.stream", row.stream},
            {"ket.ai.cache_read_tokens", row.cache_read},
            {"ket.ai.cost_micros", row.cost_micros},
            {"ket.ai.app", row[:app]},
            {"ket.ai.ttft_ms", row.ttft_ms}
          ] ++ content
        ),
      "status" => status(error?, row.error_message)
    }

    %{env_id: row.env_id, trace_id: trace, error: error?, json: json}
  end

  defp operation(kind) when kind in ["embedding", "embeddings"], do: "embeddings"
  defp operation(kind) when kind in ["", "chat", nil], do: "chat"
  defp operation(kind), do: kind

  defp finish(""), do: nil
  defp finish(reason), do: [reason]

  # the messages of the common request shapes (OpenAI, Anthropic, Gemini, Responses), else the body as sent
  defp input_messages(request) when is_binary(request) do
    case Jason.decode(request) do
      {:ok, %{} = r} ->
        case r["messages"] || r["contents"] || r["input"] do
          nil -> clip(request, @max_content)
          m -> m |> Jason.encode!() |> clip(@max_content)
        end

      _ ->
        clip(request, @max_content)
    end
  end

  defp input_messages(request) when is_list(request),
    do: request |> IO.iodata_to_binary() |> input_messages()

  defp input_messages(_), do: nil

  @doc """
  The spans of a kept request trace (`Ket.Traces.Store` span maps: raw ids, absolute unix ns, `attrs`, `events`,
  `links`); `error?` keeps every one of them through sampling. `dashboard` is the env's dashboard URL (or nil):
  a span with `ket.link.kind` / `ket.link.id` gets `ket.link.url` (`Ket.Trace.Links`).
  """
  @spec request_spans(String.t(), [map()], boolean(), String.t() | nil) :: [map()]
  def request_spans(env_id, spans, error?, dashboard) do
    # 21 §5.1: every exported span names its request, not only the root
    rid = Enum.find_value(spans, & &1.attrs["ket.request_id"])

    for s <- spans do
      attrs = if rid, do: Map.put_new(s.attrs, "ket.request_id", rid), else: s.attrs

      json = %{
        "traceId" => hex(s.trace_id),
        "spanId" => hex(s.span_id),
        "parentSpanId" => if(s.parent, do: hex(s.parent), else: ""),
        "traceState" => s.trace_state,
        "name" => s.name,
        "kind" => s.kind,
        "startTimeUnixNano" => Integer.to_string(s.start_ns),
        "endTimeUnixNano" => Integer.to_string(s.end_ns),
        "attributes" => attrs(Enum.sort(Map.to_list(link_url(attrs, dashboard)))),
        "events" =>
          Enum.map(s.events, fn e ->
            %{
              "timeUnixNano" => Integer.to_string(e["time_ns"]),
              "name" => e["name"],
              "attributes" => attrs(Enum.sort(Map.to_list(e["attributes"] || %{})))
            }
          end),
        "links" =>
          Enum.map(s.links, fn l ->
            %{
              "traceId" => l["trace_id"],
              "spanId" => l["span_id"],
              "attributes" => attrs(Enum.sort(Map.to_list(l["attributes"] || %{})))
            }
          end),
        "status" => status(s.status == 2, s.message)
      }

      %{env_id: env_id, trace_id: s.trace_id, error: error?, json: json}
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
  `{trace_id, span_id}` of the exported span of a linked record (13 §15.5): `script_invocation` (`inv_` id; its
  span as `script_spans/4` names it outside an ambient trace) or `ai_request` (`air_` id; `inbound_trace` is the
  request's adopted `traceparent` trace, which the AI span joins, else its own derived trace).
  """
  @spec span_ref(String.t(), String.t(), binary() | nil) :: {binary(), binary()}
  # shortcut: an invocation exported inside an ambient #125 span sits in that trace; the link then names the derived
  # one (its span id is right). Upgrade when invocations carry the request trace id itself.
  def span_ref("script_invocation", id, _inbound), do: {id16("inv:" <> id), id8("inv:" <> id)}

  def span_ref("ai_request", id, <<_::128>> = inbound), do: {inbound, id8("ai:" <> id)}
  def span_ref("ai_request", id, _inbound), do: {id16("ai:" <> id), id8("ai:" <> id)}

  @doc """
  The log record of a crash occurrence: `crash` holds `ts`, `trace_id` (hex or ""), `issue_id`, `crash_id`, `title`,
  `culprit`, `exception_type`, `level`, `platform`, `release`, `handled`, `user_id`.
  """
  @spec crash_log(String.t(), map()) :: map()
  def crash_log(env_id, crash) do
    trace =
      case Base.decode16(crash.trace_id || "", case: :mixed) do
        {:ok, <<_::128>> = t} -> t
        _ -> id16("crash:" <> to_string(crash.crash_id))
      end

    {num, text} = if crash.level == "fatal", do: {21, "FATAL"}, else: {17, "ERROR"}

    %{
      env_id: env_id,
      trace_id: trace,
      error: true,
      json: %{
        "timeUnixNano" => Integer.to_string(DateTime.to_unix(crash.ts, :nanosecond)),
        "observedTimeUnixNano" => Integer.to_string(System.os_time(:nanosecond)),
        "severityNumber" => num,
        "severityText" => text,
        "eventName" => "exception",
        "body" => %{"stringValue" => crash.title},
        "attributes" =>
          attrs([
            {"exception.type", crash.exception_type},
            {"exception.message", crash.title},
            {"code.function.name", crash.culprit},
            {"ket.crash.id", crash.crash_id},
            {"ket.crash.issue_id", crash.issue_id},
            {"ket.crash.level", crash.level},
            {"ket.crash.platform", crash.platform},
            {"ket.crash.release", crash.release},
            {"ket.crash.handled", crash.handled},
            {"user.id", crash[:user_id]}
          ]),
        "traceId" => hex(trace)
      }
    }
  end

  @doc """
  The export requests of `items` (one signal): one resource per env (`service.name`, `ket.env_id`, on Railway
  `ket.platform` and `cloud.region` (27 §9.2), and the `resource` attributes given: `service.instance.id`,
  `deployment.environment.name`, 21 §5.1) and one scope `ket`. `signal` `"traces"` or `"logs"`.
  """
  @spec request(String.t(), [map()], String.t(), map()) :: map()
  def request(signal, items, service, resource \\ %{}) do
    {res_key, scope_key, list_key} =
      if signal == "traces",
        do: {"resourceSpans", "scopeSpans", "spans"},
        else: {"resourceLogs", "scopeLogs", "logRecords"}

    resources =
      for {env_id, group} <- Enum.group_by(items, & &1.env_id) do
        %{
          "resource" => %{
            "attributes" =>
              attrs([
                {"service.name", service},
                {"ket.env_id", env_id} | Edge.resource() ++ Enum.sort(resource)
              ])
          },
          scope_key => [
            %{
              "scope" => %{"name" => "ket", "version" => version()},
              "schemaUrl" => @semconv,
              list_key => Enum.map(group, & &1.json)
            }
          ],
          "schemaUrl" => @semconv
        }
      end

    %{res_key => resources}
  end

  @doc "Whether `trace_id` (16 bytes) falls in `ratio` (0..1): the same trace gets the same answer everywhere."
  @spec sampled?(binary(), number()) :: boolean()
  def sampled?(_trace, ratio) when ratio >= 1, do: true
  def sampled?(_trace, ratio) when ratio <= 0, do: false
  def sampled?(<<_::64, low::56, _::bits>>, ratio), do: low < ratio * 72_057_594_037_927_936
  def sampled?(_trace, _ratio), do: true

  defp version, do: Application.spec(:ket, :vsn) |> to_string()

  defp status(true, message), do: %{"code" => 2, "message" => clip(to_string(message), 1024)}
  defp status(false, _message), do: %{"code" => 0}

  # attributes without nil or empty values; strings clipped to the receiver's 4 KiB
  defp attrs(pairs) do
    for {k, v} <- pairs, (value = any(v)) != nil, do: %{"key" => k, "value" => value}
  end

  defp any(nil), do: nil
  defp any(""), do: nil
  defp any(v) when is_binary(v), do: %{"stringValue" => clip(v, @max_attr)}
  defp any(v) when is_boolean(v), do: %{"boolValue" => v}
  defp any(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  defp any(v) when is_float(v), do: %{"doubleValue" => v}

  defp any(v) when is_list(v),
    do: %{"arrayValue" => %{"values" => v |> Enum.map(&any/1) |> Enum.reject(&is_nil/1)}}

  defp any(v) when is_atom(v), do: any(Atom.to_string(v))
  defp any(v), do: any(Jason.encode!(v))

  # OTLP strings are UTF-8: a cut inside a sequence (or invalid input) becomes U+FFFD
  defp clip(nil, _n), do: nil

  defp clip(s, n) when is_binary(s) and byte_size(s) > n,
    do: s |> binary_part(0, n) |> String.replace_invalid()

  defp clip(s, _n) when is_binary(s), do: String.replace_invalid(s)
  defp clip(s, n) when is_list(s), do: clip(IO.iodata_to_binary(s), n)

  defp blank(v, fallback) when v in [nil, ""], do: to_string(fallback)
  defp blank(v, _fallback), do: to_string(v)

  defp id16(seed), do: binary_part(:crypto.hash(:sha256, seed), 0, 16)
  defp id8(seed), do: binary_part(:crypto.hash(:sha256, seed), 16, 8)

  defp hex(bin), do: Base.encode16(bin, case: :lower)

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(n) when is_float(n) and n >= 0, do: round(n)
  defp int(_), do: 0
end
