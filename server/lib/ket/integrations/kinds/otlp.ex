defmodule Ket.Integrations.Kinds.Otlp do
  @moduledoc """
  Kind `otlp` (12 §6.3, #238): an OTLP/HTTP endpoint that receives an environment's script invocation spans, AI
  proxy spans (GenAI semantic conventions), script logs, kept request traces (13 §14, with `ket.link.*` attributes
  and span links) and, optionally, crash occurrences as log records and the env's product metrics (21 §5.4, signal
  `ket_product_metrics`, pushed by `Ket.Obs.ProductMetrics` in the install's `metrics_temporality`). The
  buffering, sampling and retries live in `Ket.Otel.Export`; this module only knows the wire: `post/3` sends one
  `Export*ServiceRequest`, given as an OTLP/JSON map, to `<endpoint>/v1/traces`, `/v1/logs` or `/v1/metrics` as `http/protobuf`
  (the gpb modules `opentelemetry_exporter` ships, `proto/1` converts) or `http/json`, gzip-compressed by default,
  with the install's `headers` (a credential: Grafana Cloud's `Authorization: Basic <instance-id:token>`, Honeycomb's
  `x-honeycomb-team`, ...).

  `test/2` sends one span named `ket.integration.test`; `health/2` an empty trace request (OTLP accepts it and stores
  nothing), so a wrong endpoint or token shows as `failing`.
  """
  @behaviour Ket.Integrations.Kind

  @signals ~w(script_spans ai_spans script_logs crash_logs request_traces ket_product_metrics)
  @default_signals ~w(script_spans ai_spans script_logs request_traces)
  @retryable [429, 502, 503, 504]
  @timeout 10_000
  @mods %{
    "traces" => {:opentelemetry_exporter_trace_service_pb, :export_trace_service_request},
    "logs" => {:opentelemetry_exporter_logs_service_pb, :export_logs_service_request},
    "metrics" => {:opentelemetry_exporter_metrics_service_pb, :export_metrics_service_request}
  }
  @ints ~w(startTimeUnixNano endTimeUnixNano timeUnixNano observedTimeUnixNano count bucketCounts zeroCount intValue)
  @ids ~w(traceId spanId parentSpanId)
  @data ~w(gauge sum histogram exponentialHistogram summary)
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  @imf_date ~r/\A[A-Z][a-z]{2}, (\d{2}) ([A-Z][a-z]{2}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT\z/

  @impl true
  def meta,
    do: %{
      title: "OpenTelemetry (OTLP)",
      category: :observability,
      description:
        "Script invocations, AI requests and script logs as OTLP spans and logs to any collector or backend.",
      docs: "docs/guides/opentelemetry.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "endpoint" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 2048,
          "title" => "Endpoint",
          "description" => "Base URL; /v1/traces and /v1/logs are appended",
          "examples" => ["https://otlp-gateway-prod-eu-west-2.grafana.net/otlp"]
        },
        "protocol" => %{
          "type" => "string",
          "title" => "Protocol",
          "enum" => ["http/protobuf", "http/json"],
          "default" => "http/protobuf"
        },
        "compression" => %{
          "type" => "string",
          "title" => "Compression",
          "enum" => ["gzip", "none"],
          "default" => "gzip"
        },
        "headers" => %{
          "type" => "object",
          "title" => "Headers",
          "writeOnly" => true,
          "additionalProperties" => %{"type" => "string", "maxLength" => 4096},
          "description" => "Sent with every export, e.g. Authorization"
        },
        "signals" => %{
          "type" => "array",
          "title" => "Signals",
          "items" => %{"type" => "string", "enum" => @signals},
          "maxItems" => 6,
          "default" => @default_signals,
          "description" => "ket_product_metrics: the environment's product metrics every interval"
        },
        "metrics_temporality" => %{
          "type" => "string",
          "title" => "Product metrics temporality",
          "enum" => ["cumulative", "delta"],
          "default" => "cumulative"
        },
        "sample_ratio" => %{
          "type" => "number",
          "title" => "Sample ratio",
          "minimum" => 0,
          "maximum" => 1,
          "default" => 1,
          "description" => "Share of traces kept; errors are always kept"
        },
        "bridge_spans" => %{
          "type" => "boolean",
          "title" => "Bridge call spans",
          "default" => true,
          "description" => "A child span per bridge call of a script"
        },
        "ai_content" => %{
          "type" => "boolean",
          "title" => "Prompt and completion content",
          "default" => false,
          "description" => "Only for requests logged with bodies"
        },
        "service_name" => %{
          "type" => "string",
          "title" => "Service name",
          "maxLength" => 128,
          "default" => "ket"
        }
      },
      "required" => ["endpoint"]
    }

  @impl true
  def capabilities, do: ["telemetry_sink"]

  @doc "The signals an install exports (`signals`, default script spans, AI spans, script logs and request traces)."
  @spec signals(map()) :: [String.t()]
  def signals(install), do: install.config["signals"] || @default_signals

  @doc """
  The `signals` setting of a `telemetry_sink` install that exports Ket's own data: the choices among those that
  travel on `otel` signals (`traces`, `logs`), default the ones it can carry of script spans, AI spans, script logs
  and kept request traces (21 §5.1). The observability kinds merge it into their settings.
  """
  @spec signals_property([String.t()]) :: map() | nil
  def signals_property(otel) do
    choices =
      Enum.filter(@signals, fn s ->
        if s in ~w(script_logs crash_logs), do: "logs" in otel, else: "traces" in otel
      end)

    if choices != [],
      do: %{
        "type" => "array",
        "title" => "Ket data sent",
        "items" => %{"type" => "string", "enum" => choices},
        "maxItems" => length(choices),
        "default" => Enum.filter(@default_signals, &(&1 in choices))
      }
  end

  @impl true
  def test(install, _opts) do
    now = System.os_time(:nanosecond)
    id = :crypto.strong_rand_bytes(16)

    span = %{
      "traceId" => Base.encode16(id, case: :lower),
      "spanId" => Base.encode16(binary_part(id, 0, 8), case: :lower),
      "name" => "ket.integration.test",
      "kind" => 1,
      "startTimeUnixNano" => Integer.to_string(now - 1_000_000),
      "endTimeUnixNano" => Integer.to_string(now),
      "attributes" => [
        %{"key" => "ket.integration", "value" => %{"stringValue" => install.name}}
      ]
    }

    req = %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" => [
              %{
                "key" => "service.name",
                "value" => %{"stringValue" => install.config["service_name"] || "ket"}
              }
            ]
          },
          "scopeSpans" => [%{"scope" => %{"name" => "ket"}, "spans" => [span]}]
        }
      ]
    }

    case post(install, "traces", req) do
      :ok -> {:ok, %{sent: true}}
      {:retry, _} -> {:error, "the collector is busy (retryable status)"}
      {:error, msg} -> {:error, msg}
    end
  end

  @impl true
  def health(install, _opts) do
    case post(install, "traces", %{"resourceSpans" => []}) do
      :ok -> :ok
      {:retry, _} -> {:error, "the collector is busy (retryable status)"}
      {:error, msg} -> {:error, msg}
    end
  end

  @doc """
  Posts one export request of `signal` (`"traces"`, `"logs"` or `"metrics"`, an OTLP/JSON map). `:ok` on 2xx; `{:retry,
  after_ms | nil}` on 429/502/503/504 (with the `Retry-After` delay when the collector sent one) and on transport
  errors (the OTLP spec's retryable cases); `{:error, message}` otherwise.
  """
  @spec post(map(), String.t(), map()) ::
          :ok | {:retry, non_neg_integer() | nil} | {:error, String.t()}
  def post(install, signal, req) do
    config = install.config
    url = String.trim_trailing(config["endpoint"] || "", "/") <> "/v1/" <> signal
    {ctype, body} = encode(config["protocol"], signal, req)
    {encoding, body} = compress(config["compression"], body)

    headers =
      [{"content-type", ctype} | encoding] ++
        for(
          {k, v} <- Map.get(install.credentials, "headers") || %{},
          is_binary(v),
          do: {String.downcase(k), v}
        )

    opts = [
      timeout: setting(:timeout, @timeout),
      allow_private: true,
      allow_hosts: setting(:allow_hosts, [])
    ]

    answer(Ket.Egress.request("POST", url, headers, body, opts))
  end

  defp answer({:ok, %{status: s}}) when s in 200..299, do: :ok

  defp answer({:ok, %{status: s} = resp}) when s in @retryable,
    do: {:retry, retry_after(resp.headers)}

  defp answer({:ok, %{status: s}}), do: {:error, "HTTP #{s}"}
  defp answer({:error, {:blocked, r}}), do: {:error, "blocked target (#{r})"}
  defp answer({:error, :invalid_url}), do: {:error, "invalid endpoint"}
  defp answer({:error, :nxdomain}), do: {:error, "nxdomain"}
  # connection refused, reset, timeout: retryable per the OTLP spec
  defp answer({:error, _transport}), do: {:retry, nil}

  defp encode("http/json", _signal, req), do: {"application/json", Jason.encode_to_iodata!(req)}

  defp encode(_protobuf, signal, req), do: {"application/x-protobuf", protobuf(signal, req)}

  @doc "An OTLP/JSON export request of `signal` (`traces` or `logs`) as its `http/protobuf` body."
  @spec protobuf(String.t(), map()) :: binary()
  def protobuf(signal, req) do
    {mod, msg} = Map.fetch!(@mods, signal)
    # loaded first: `proto/1` maps keys to the field atoms the module defines
    Code.ensure_loaded!(mod)
    mod.encode_msg(proto(req), msg)
  end

  defp compress("none", body), do: {[], body}
  defp compress(_gzip, body), do: {[{"content-encoding", "gzip"}], :zlib.gzip(body)}

  @doc """
  `Retry-After` in milliseconds: delay-seconds or an HTTP date (RFC 9110 §10.2.3); nil when absent or invalid.
  """
  @spec retry_after([{String.t(), String.t()}]) :: non_neg_integer() | nil
  def retry_after(headers) do
    case List.keyfind(headers, "retry-after", 0) do
      {_, v} -> parse_retry_after(String.trim(v))
      nil -> nil
    end
  end

  defp parse_retry_after(v) do
    with :error <- seconds(v),
         [_, d, mon, y, h, mi, s] <- Regex.run(@imf_date, v),
         m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
         {:ok, at} <-
           NaiveDateTime.new(
             String.to_integer(y),
             m + 1,
             String.to_integer(d),
             String.to_integer(h),
             String.to_integer(mi),
             String.to_integer(s)
           ) do
      max(DateTime.diff(DateTime.from_naive!(at, "Etc/UTC"), DateTime.utc_now(), :millisecond), 0)
    else
      ms when is_integer(ms) -> ms
      _ -> nil
    end
  end

  defp seconds(v) do
    case Integer.parse(v) do
      {s, ""} when s >= 0 -> s * 1000
      _ -> :error
    end
  end

  @doc """
  An OTLP/JSON map as the gpb map protobuf encodes: lowerCamelCase keys to the gpb atoms, hex ids to bytes, 64-bit
  integers (strings or numbers) to integers, `AnyValue`s and metric data to their oneofs.
  """
  @spec proto(term()) :: term()
  def proto(%{} = m) do
    Map.new(m, fn {k, v} ->
      case {k, v} do
        {k, %{} = d} when k in @data -> {:data, {key(k), proto(d)}}
        {"asDouble", f} -> {:value, {:as_double, f * 1.0}}
        {"asInt", i} -> {:value, {:as_int, int(i)}}
        {k, v} when k in @ids -> {key(k), Base.decode16!(v, case: :mixed)}
        {k, v} when k in @ints -> {key(k), ints(v)}
        {"attributes", kvs} -> {:attributes, Enum.map(kvs, &kv/1)}
        {"body", any} -> {:body, any(any)}
        {k, v} -> {key(k), proto(v)}
      end
    end)
  end

  def proto(l) when is_list(l), do: Enum.map(l, &proto/1)
  def proto(v), do: v

  defp kv(%{"key" => k, "value" => v}), do: %{key: k, value: any(v)}

  defp any(%{"stringValue" => s}), do: %{value: {:string_value, s}}
  defp any(%{"boolValue" => b}), do: %{value: {:bool_value, b}}
  defp any(%{"intValue" => i}), do: %{value: {:int_value, int(i)}}
  defp any(%{"doubleValue" => f}), do: %{value: {:double_value, f * 1.0}}
  defp any(%{"bytesValue" => b}), do: %{value: {:bytes_value, Base.decode64!(b)}}

  defp any(%{"arrayValue" => %{"values" => vs}}),
    do: %{value: {:array_value, %{values: Enum.map(vs, &any/1)}}}

  defp any(%{"kvlistValue" => %{"values" => kvs}}),
    do: %{value: {:kvlist_value, %{values: Enum.map(kvs, &kv/1)}}}

  defp any(_), do: %{}

  # the gpb modules define every field atom, so nothing new is created
  defp key(k), do: k |> Macro.underscore() |> String.to_existing_atom()

  defp ints(l) when is_list(l), do: Enum.map(l, &int/1)
  defp ints(v), do: int(v)

  defp int(i) when is_integer(i), do: i
  defp int(s) when is_binary(s), do: String.to_integer(s)

  defp setting(key, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, default)
end
