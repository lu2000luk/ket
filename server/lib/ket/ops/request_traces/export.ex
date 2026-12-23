defmodule Ket.Ops.RequestTraces.Export do
  @moduledoc "Op `request_traces.export` (21 §5.1, #401): one kept request trace as a file or sent to an install."
  alias Ket.Error
  alias Ket.Ops.RequestTraces.{Shared, Trace}
  alias Ket.Otel.Export, as: OtelExport
  alias Ket.Traces.Export, as: TraceExport
  alias Ket.Traces.{Links, Read}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesExportInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{
          type: :string,
          maxLength: 128,
          description: "`req_...`, `air_...`, a 32-hex trace id or the client's x-request-id"
        },
        format: %Schema{
          type: :string,
          enum: ["otlp_json", "otlp_proto", "zipkin_json", "jaeger_json"],
          description: "the file's format (default otlp_json); ignored with a destination"
        },
        destination: %Schema{
          type: :string,
          pattern: "^int_[0-9a-z]{26}$",
          description:
            "`int_...` of an export integration (telemetry_sink) of the environment: send there instead"
        },
        include_federated: %Schema{
          type: :boolean,
          description: "add the customer's spans of the same trace that Ket stores"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "for a trace or client id: default 24 hours ago"
        },
        to: %Schema{type: :string, format: :"date-time"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RequestTracesExportOutput",
      type: :object,
      properties: %{
        request_id: %Schema{type: :string},
        trace_id: %Schema{type: :string},
        format: %Schema{type: :string, nullable: true, description: "null when sent"},
        filename: %Schema{type: :string, nullable: true},
        content_type: %Schema{type: :string, nullable: true},
        encoding: %Schema{
          type: :string,
          nullable: true,
          description: "utf8, or base64 for otlp_proto"
        },
        content: %Schema{type: :string, nullable: true, description: "the file; null when sent"},
        bytes: %Schema{type: :integer, nullable: true},
        span_count: %Schema{type: :integer},
        customer_span_count: %Schema{type: :integer},
        sources: %Schema{
          type: :array,
          description: "where customer spans were read (include_federated)",
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              status: %Schema{type: :string, enum: ["ok", "error"]},
              spans: %Schema{type: :integer},
              took_ms: %Schema{type: :integer},
              error: %Schema{type: :string, nullable: true}
            }
          }
        },
        sent: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            integration_id: %Schema{type: :string},
            name: %Schema{type: :string},
            kind: %Schema{type: :string}
          }
        }
      }
    })
  end

  @otlp_example ~s({"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"ket"}}]},"scopeSpans":[{"scope":{"name":"ket"},"spans":[{"traceId":"0193a1b2c3d4e5f60718293a4b5c6d7e","spanId":"9f8e7d6c5b4a3921","name":"POST /ai/v1/chat/completions","kind":2}]}]}]})

  use Ket.Op,
    name: "request_traces.export",
    summary: "Export a request trace",
    description: """
    Exports one kept request (req_ or air_ id, 32-hex trace id or client x-request-id, as request_traces.get) as a
    file for other tracing tools: format otlp_json (default), otlp_proto (base64 content), zipkin_json or
    jaeger_json (opens in Jaeger UI). Spans carry ket.request_id, the ket.link.* attributes of records you may open
    with ket.link.url (their dashboard URL) and span links; the resource has service.name ket,
    service.instance.id and deployment.environment.name. include_federated adds the customer's spans of the same
    trace that Ket stores (sources says where they came from). With destination (an int_ export integration of
    the environment, see integrations.list capability telemetry_sink) the trace is sent there in that
    integration's own format instead and sent names it; needs integrations:read. Masked like request_traces.get.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/request-traces/:id/export"},
    risk: :read,
    audit_read: true,
    toolset: :insights,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
          format: "otlp_json"
        },
        output: %{
          request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
          trace_id: "0193a1b2c3d4e5f60718293a4b5c6d7e",
          format: "otlp_json",
          filename: "req_01jf8x2m4kq7w3v9b5n6t0r1yz.otlp.json",
          content_type: "application/json",
          encoding: "utf8",
          content: @otlp_example,
          bytes: byte_size(@otlp_example),
          span_count: 1,
          customer_span_count: 0,
          sources: [],
          sent: nil
        },
        note: "a kept request as an OTLP/JSON file"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
          destination: "int_01h455vb4pex5vsknk084sn02q",
          include_federated: true
        },
        output: %{
          request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
          trace_id: "0193a1b2c3d4e5f60718293a4b5c6d7e",
          format: nil,
          filename: nil,
          content_type: nil,
          encoding: nil,
          content: nil,
          bytes: nil,
          span_count: 41,
          customer_span_count: 6,
          sources: [%{name: "local", status: "ok", spans: 6, took_ms: 12, error: nil}],
          sent: %{integration_id: "int_01h455vb4pex5vsknk084sn02q", name: "tempo", kind: "otlp"}
        },
        note: "sent with the customer's spans to an OTLP integration"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    mask? = Trace.mask?(actor, target)
    read = Keyword.take(opts, [:conn, :database]) ++ [mask_pii: mask?]

    with :ok <- destination_allowed(actor, target, input),
         {:ok, got} <-
           Read.get(
             target.env_id,
             input.id,
             read ++ [from: Shared.dt(input.from), to: Shared.dt(input.to)]
           ) do
      dashboard = OtelExport.dashboard(target.env_id, target.project_id, target.org_id)
      ket = TraceExport.spans(%{got | spans: visible(actor, target, got)}, target, dashboard)

      {customer, sources} =
        if input.include_federated,
          do: TraceExport.customer_spans(target.env_id, got.trace, ket, read),
          else: {[], []}

      base = %{
        request_id: got.trace.request_id,
        trace_id: got.trace.trace_id,
        span_count: length(ket),
        customer_span_count: length(customer),
        sources: sources
      }

      deliver(input, target, ket ++ customer, base)
    end
  end

  defp destination_allowed(_actor, _target, %{destination: nil}), do: :ok

  defp destination_allowed(actor, target, _input) do
    if Ket.Authz.can?(actor, "integrations:read", target),
      do: :ok,
      else: {:error, Error.new(:forbidden, "sending to an integration needs integrations:read")}
  end

  # the spans as request_traces.get shows them to this caller: links of kinds it may not open stripped
  defp visible(actor, target, %{trace: row, spans: spans}) do
    # a Worker's spans are the customer's (another trace id when joined by ray id): include_federated adds them
    spans = Enum.reject(spans, &(&1.attributes["ket.source"] == "cloudflare"))
    allowed = Trace.allow(actor, target)

    resolved =
      Links.resolve(actor, target, row.links, Enum.map(spans, &%{"attributes" => &1.attributes}))

    spans
    |> Enum.zip_with(resolved.spans, &%{&1 | attributes: &2["attributes"]})
    |> Enum.map(fn s ->
      %{s | links: Enum.filter(s.links, &allowed.(&1.attributes["ket.link.kind"] || ""))}
    end)
  end

  defp deliver(%{destination: dest}, target, spans, base) when is_binary(dest) do
    with {:ok, sent} <- TraceExport.send_to(target.env_id, dest, spans),
         do: {:ok, Map.merge(base, Map.merge(empty_file(), %{sent: sent}))}
  end

  defp deliver(input, _target, spans, base) do
    format = input.format || "otlp_json"

    with {:ok, file} <- TraceExport.encode(format, spans) do
      binary? = format == "otlp_proto"

      {:ok,
       Map.merge(base, %{
         format: format,
         filename: "#{base.request_id}.#{file.filename}",
         content_type: file.content_type,
         encoding: if(binary?, do: "base64", else: "utf8"),
         content: if(binary?, do: Base.encode64(file.content), else: file.content),
         bytes: byte_size(file.content),
         sent: nil
       })}
    end
  end

  defp empty_file,
    do: %{
      format: nil,
      filename: nil,
      content_type: nil,
      encoding: nil,
      content: nil,
      bytes: nil
    }
end
