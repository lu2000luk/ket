defmodule Ket.Ops.Ingest.ListWarnings do
  @moduledoc "Op `ingest.list_warnings` (02 §13, §15): ingestion warnings of an environment, aggregated per code and event."

  alias Ket.Ingest.Warnings
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  @day_ms 86_400_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IngestListWarningsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "inclusive; default `to` - 24 h"
        },
        to: %Schema{type: :string, format: :"date-time", description: "exclusive; default now"},
        code: %Schema{
          type: :array,
          items: %Schema{type: :string, maxLength: 64},
          maxItems: 50,
          description: "only these codes"
        },
        event: %Schema{type: :string, maxLength: 200, description: "only this event name"},
        lib: %Schema{
          type: :string,
          maxLength: 64,
          description: "only warnings from this SDK (`$lib`)"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IngestListWarningsOutput",
      type: :object,
      properties: %{
        warnings: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              code: %Schema{type: :string},
              event: %Schema{type: :string, description: "empty for per-batch warnings"},
              count: %Schema{type: :integer},
              first_seen: %Schema{type: :string, format: :"date-time"},
              last_seen: %Schema{type: :string, format: :"date-time"},
              sample: %Schema{type: :string, description: "the latest sample (≤ 2 KiB), or empty"},
              libs: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "the SDKs (`$lib`) it came from"
              }
            }
          }
        }
      },
      required: [:warnings]
    })
  end

  use Ket.Op,
    name: "ingest.list_warnings",
    summary: "List an environment's ingestion warnings",
    description: """
    Ingestion warnings (truncated values, adjusted timestamps, rejected events, malformed batches, consent drops, ...)
    of one environment in a time range (default the last 24 h; kept 30 days), aggregated per `code` and `event` with
    the total `count`, `first_seen`/`last_seen` and the latest sample, most frequent first. Per-batch warnings have
    an empty `event`. Filters: `code` (list; the plan names value_truncated and too_many_properties also match
    string_truncated and properties_truncated), `event`, `lib` (SDK), `limit` (≤ 1000).
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ingest/warnings"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", code: ["future_timestamp"]},
        output: %{
          warnings: [
            %{
              code: "future_timestamp",
              event: "checkout",
              count: 14,
              first_seen: "2026-03-01T10:00:00.000Z",
              last_seen: "2026-03-01T11:00:00.000Z",
              sample: "timestamp 13 h ahead"
            }
          ]
        },
        note: "events whose timestamps were in the future, last 24 h"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    to =
      if input.to,
        do: DateTime.to_unix(input.to, :millisecond),
        else: System.os_time(:millisecond)

    from = if input.from, do: DateTime.to_unix(input.from, :millisecond), else: to - @day_ms

    filters = %{
      from: from,
      to: to,
      code: input.code,
      event: input.event,
      lib: input.lib,
      limit: input.limit || 100
    }

    with {:ok, warnings} <-
           Warnings.list(
             opts[:target].env_id,
             filters,
             Keyword.merge(Keyword.take(opts, [:conn]),
               database: Query.database()
             )
           ),
         do: {:ok, %{warnings: warnings}}
  end
end
