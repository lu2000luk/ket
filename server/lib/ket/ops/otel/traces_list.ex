defmodule Ket.Ops.Otel.TracesList do
  @moduledoc "Op `otel_traces.list` (12 §6.4): the environment's OpenTelemetry traces, newest first."

  alias Ket.Ops.Otel.{Common, TraceSummary}
  alias Ket.Otel.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "trace start >= from (default 24 h ago)"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "trace start < to (default now)"
        },
        service: %Schema{type: :string, maxLength: 255, description: "the root span's service"},
        q: %Schema{type: :string, maxLength: 255, description: "text in the root span's name"},
        min_duration_ms: %Schema{type: :integer, minimum: 0},
        max_duration_ms: %Schema{type: :integer, minimum: 0},
        errors: %Schema{type: :boolean, description: "only traces with an error span"},
        user_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "`usr_` id: traces with a span of this user"
        },
        trace_id: %Schema{type: :string, maxLength: 32},
        limit: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 50"},
        after: %Schema{type: :string, maxLength: 200, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelTracesListOutput",
      type: :object,
      properties: %{
        traces: %Schema{type: :array, items: TraceSummary},
        next: %Schema{type: :string, nullable: true, description: "cursor of the next page"},
        histogram: %Schema{
          type: :array,
          nullable: true,
          description:
            "first page only: trace durations in power-of-two buckets [min_ms, max_ms)",
          items: %Schema{
            type: :object,
            properties: %{
              min_ms: %Schema{type: :integer},
              max_ms: %Schema{type: :integer},
              count: %Schema{type: :integer}
            }
          }
        },
        services: %Schema{
          type: :array,
          nullable: true,
          items: %Schema{type: :string},
          description: "first page only: the services that sent spans in the window"
        }
      }
    })
  end

  use Ket.Op,
    name: "otel_traces.list",
    summary: "List OpenTelemetry traces",
    description: """
    Lists the traces the environment received over OTLP (POST /otlp/v1/traces), newest start first (default 50, at
    most 200 per page; pass `next` as `after`). Window from/to (default the last 24 hours). Filters: service and q
    (the root span's service and name), min/max duration in ms, errors (traces with an error span), user_id (`usr_`)
    and trace_id. Each row: trace id, start, duration, root service and name, span and error counts, a user. The
    first page also returns a duration histogram and the services seen; otel_traces.get returns the spans.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/otel/traces"},
    risk: :read,
    toolset: :events,
    page_items: :traces,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", errors: true, limit: 1},
        output: %{
          traces: [
            %{
              trace_id: "5b8efff798038103d269b633813fc60c",
              start: "2026-11-20T10:00:00.123Z",
              duration_ms: 250,
              root_service: "checkout",
              root_name: "POST /cart/checkout",
              span_count: 3,
              error_count: 1,
              user_id: "usr_01h455vb4pex5vsknk084sn02q"
            }
          ],
          next: "MTc2MzYzMjgwMDEyMzo1YjhlZmZmNzk4MDM4MTAzZDI2OWI2MzM4MTNmYzYwYw",
          histogram: [%{min_ms: 128, max_ms: 256, count: 1}],
          services: ["checkout", "payments"]
        },
        note: "the newest trace with an error"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    {from, to} = Common.window(input, 86_400)

    with {:ok, user} <- Common.user_uuid(input.user_id),
         {:ok, tid} <- trace_id(input.trace_id) do
      filters =
        input
        |> Ket.Op.params()
        |> Map.take([:service, :q, :min_duration_ms, :max_duration_ms, :errors, :limit, :after])
        |> Map.merge(%{from: from, to: to, user_uuid: user, trace_id: tid})

      Read.traces(opts[:target].env_id, filters, Common.read_opts(actor, opts))
    end
  end

  defp trace_id(nil), do: {:ok, nil}
  defp trace_id(id), do: Read.trace_hex(id)
end
