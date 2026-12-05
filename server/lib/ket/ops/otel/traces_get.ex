defmodule Ket.Ops.Otel.TracesGet do
  @moduledoc """
  Op `otel_traces.get` (12 §6.4): one OpenTelemetry trace with its spans (the waterfall) and the AI proxy requests
  and crash occurrences that carry its trace id (only those the caller may read).
  """

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Ops.Otel.{Common, Span}
  alias Ket.Otel.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        trace_id: %Schema{
          type: :string,
          minLength: 32,
          maxLength: 32,
          description: "32 hex characters"
        },
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "optional: spans that started >= from"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "optional: spans that started < to"
        }
      },
      required: [:env_id, :trace_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesGetOutput",
      type: :object,
      properties: %{
        trace_id: %Schema{type: :string},
        start: %Schema{type: :string, format: :"date-time"},
        duration_ms: %Schema{type: :number},
        span_count: %Schema{type: :integer},
        error_count: %Schema{type: :integer},
        services: %Schema{type: :array, items: %Schema{type: :string}},
        spans: %Schema{type: :array, items: Span, description: "start order; at most 5000"},
        truncated: %Schema{type: :boolean, description: "the trace has more than 5000 spans"},
        ai_requests: %Schema{
          type: :array,
          nullable: true,
          description: "AI proxy requests of this trace (null without ai:read)",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "`air_` id"},
              ts: %Schema{type: :string, format: :"date-time"},
              span_id: %Schema{type: :string, nullable: true, description: "the inbound span"},
              model: %Schema{type: :string},
              status: %Schema{type: :string},
              latency_ms: %Schema{type: :integer, nullable: true}
            }
          }
        },
        crashes: %Schema{
          type: :array,
          nullable: true,
          description: "crash occurrences of this trace (null without crashes:read)",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "event id (UUID)"},
              ts: %Schema{type: :string, format: :"date-time"},
              level: %Schema{type: :string},
              exception_type: %Schema{type: :string},
              message: %Schema{type: :string},
              issue_id: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "otel_traces.get",
    summary: "Get an OpenTelemetry trace with its spans",
    description: """
    Returns one trace the environment received over OTLP: start, duration, span and error counts, services and its
    spans in start order (at most 5000; `truncated` past that), each with parent, name, kind, status, service,
    offset_ns from the trace start, duration_ns, attributes, resource attributes, events and links. Also the AI proxy
    requests (`air_` ids, for ai:read) and crash occurrences (for crashes:read) whose trace id matches. Optional
    from/to bound the read. Without pii:read distinct_id is null and PII in crash messages is masked. `not_found`
    when no span has that trace id.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/otel/traces/:trace_id"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          trace_id: "5b8efff798038103d269b633813fc60c"
        },
        output: %{
          trace_id: "5b8efff798038103d269b633813fc60c",
          start: "2026-11-20T10:00:00.123Z",
          duration_ms: 250.0,
          span_count: 1,
          error_count: 0,
          services: ["checkout"],
          spans: [
            %{
              span_id: "eee19b7ec3c1b174",
              parent_span_id: nil,
              name: "POST /cart/checkout",
              kind: "server",
              status: "ok",
              status_message: nil,
              service: "checkout",
              scope: "io.opentelemetry.http",
              ts: "2026-11-20T10:00:00.123Z",
              offset_ns: 0,
              duration_ns: 250_000_000,
              attributes: %{"http.request.method" => "POST", "http.response.status_code" => 200},
              resource: %{"service.name" => "checkout"},
              events: [],
              links: [],
              user_id: nil,
              distinct_id: nil,
              session_id: nil
            }
          ],
          truncated: false,
          ai_requests: [],
          crashes: []
        },
        note: "a one-span trace"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    links =
      Enum.filter(
        [ai_requests: "ai:read", crashes: "crashes:read"],
        &Ket.Authz.can?(actor, elem(&1, 1), target)
      )

    filters = %{from: input.from, to: input.to, links: Keyword.keys(links)}
    read_opts = Common.read_opts(actor, opts)

    with {:ok, trace} <- Read.trace(target.env_id, input.trace_id, filters, read_opts) do
      {:ok, mask(trace, read_opts[:mask_pii], target)}
    end
  end

  # OD-26 (06 §5.4.3): PII left in crash messages is masked for readers without pii:read
  defp mask(%{crashes: [_ | _] = crashes} = trace, true, target) do
    policy = Policy.for_env(target.env)
    %{trace | crashes: Enum.map(crashes, &%{&1 | message: PII.mask(&1.message, policy)})}
  end

  defp mask(trace, _mask?, _target), do: trace
end
