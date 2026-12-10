defmodule Ket.Ops.Otel.LogsSearch do
  @moduledoc "Op `otel_logs.search` (12 §6.4): search the environment's OpenTelemetry log records."

  alias Ket.Ops.Otel.{AttributeFilter, Common, LogRecord}
  alias Ket.Otel.Read
  alias OpenApiSpex.Schema

  @severities %{
    "trace" => 1,
    "debug" => 5,
    "info" => 9,
    "warn" => 13,
    "error" => 17,
    "fatal" => 21
  }

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OtelLogsSearchInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "record time >= from (default 1 h ago)"
        },
        to: %Schema{
          type: :string,
          format: :"date-time",
          description: "record time < to (default now)"
        },
        severity: %Schema{
          type: :string,
          enum: ~w(trace debug info warn error fatal),
          description: "minimum severity"
        },
        service: %Schema{type: :string, maxLength: 255},
        q: %Schema{
          type: :string,
          maxLength: 1000,
          description: "case-insensitive text in the body"
        },
        trace_id: %Schema{type: :string, maxLength: 32},
        span_id: %Schema{type: :string, maxLength: 16},
        user_id: %Schema{type: :string, maxLength: 64, description: "`usr_` id"},
        attributes: %Schema{
          type: :array,
          maxItems: 10,
          items: AttributeFilter.schema(),
          description: "record attributes that must equal these values"
        },
        resource: %Schema{
          type: :array,
          maxItems: 10,
          items: AttributeFilter.schema(),
          description: "resource attributes that must equal these values (e.g. ket.krm.monitor)"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 500, description: "default 100"},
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
      title: "OtelLogsSearchOutput",
      type: :object,
      properties: %{
        logs: %Schema{type: :array, items: LogRecord},
        next: %Schema{type: :string, nullable: true, description: "cursor of the next page"}
      }
    })
  end

  use Ket.Op,
    name: "otel_logs.search",
    summary: "Search OpenTelemetry logs",
    description: """
    Searches the log records the environment received over OTLP (POST /otlp/v1/logs), newest first (default 100, at
    most 500 per page; pass `next` as `after`). Window from/to (default the last hour). Filters: severity (minimum:
    trace, debug, info, warn, error, fatal), service, q (case-insensitive text in the body), trace_id and span_id
    (a trace's logs), user_id (`usr_`), attributes and resource (record and resource attributes, `[{key, value}]`,
    all must equal; a KRM node's logs: service krm, resource ket.krm.monitor). Each record: time,
    severity, body, event name, service, trace and span ids, attributes and resource attributes; distinct_id is null
    without pii:read.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/otel/logs/search"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    page_items: :logs,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", severity: "error", limit: 1},
        output: %{
          logs: [
            %{
              ts: "2026-11-20T10:00:00.123Z",
              severity_number: 17,
              severity: "error",
              body: "payment declined",
              event_name: "payment.failed",
              service: "payments",
              trace_id: "5b8efff798038103d269b633813fc60c",
              span_id: "eee19b7ec3c1b175",
              scope: nil,
              attributes: %{"attempt" => 3},
              resource: %{"service.name" => "payments"},
              user_id: nil,
              distinct_id: nil
            }
          ],
          next: nil
        },
        note: "the newest error log"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    {from, to} = Common.window(input, 3600)

    with {:ok, user} <- Common.user_uuid(input.user_id) do
      filters =
        input
        |> Ket.Op.params()
        |> Map.take([:service, :q, :limit, :after])
        |> Map.merge(%{
          trace_id: input.trace_id && String.downcase(input.trace_id),
          span_id: input.span_id && String.downcase(input.span_id),
          from: from,
          to: to,
          user_uuid: user,
          severity: @severities[input.severity],
          attributes: pairs(input.attributes),
          resource: pairs(input.resource)
        })

      Read.logs(opts[:target].env_id, filters, Common.read_opts(actor, opts))
    end
  end

  defp pairs(list), do: for(a <- list || [], do: {field(a, :key), field(a, :value)})

  defp field(m, k), do: Map.get(m, k) || Map.get(m, to_string(k))
end
