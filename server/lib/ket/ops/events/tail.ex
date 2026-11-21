defmodule Ket.Ops.Events.Tail do
  @moduledoc """
  Op `events.tail` (02 §15, 08 §2.7): authorizes a live tail of an environment and returns its normalized filter. The
  stream itself is `GET /api/v1/environments/:env_id/events/tail` (SSE, `KetWeb.EventsTail`), which runs this Op at
  connect and on every heartbeat.
  """

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsTailInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        event: %Schema{
          type: :array,
          items: %Schema{type: :string, maxLength: 200},
          maxItems: 20,
          description: "only these event names"
        },
        user: %Schema{
          type: :string,
          maxLength: 200,
          description: "only events whose distinct id, app user id or anonymous id is this"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsTailFrame",
      description: """
      One SSE `rows` event every 100 ms while rows arrive: `rows` (event, ts, uuid, distinct_id, anonymous_id,
      app_user_id, session_id, verified, groups, properties, truncated), `dropped` (rows over this stream's 1,000/s cap),
      `sampled_out` (events the edge left out of the env's sample) and `seq`.
      """,
      type: :object,
      properties: %{
        rows: %Schema{type: :array, items: %Schema{type: :object}},
        dropped: %Schema{type: :integer},
        sampled_out: %Schema{type: :integer},
        seq: %Schema{type: :integer}
      },
      required: [:rows, :dropped, :sampled_out, :seq]
    })
  end

  use Ket.Op,
    name: "events.tail",
    summary: "Stream an environment's live events",
    description: """
    Opens a live tail of the events an environment accepts (Server-Sent Events). Optional filters: `event` (names)
    and `user` (a distinct id). The edge samples to 1,000 events/s per environment and each stream is capped at
    1,000 rows/s; rows over the cap are counted in `dropped`. Properties over 1.5 kB are elided (`truncated`).
    A stream, so it is not available to models.
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/events/tail"},
    risk: :read,
    toolset: :events,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", event: ["checkout"]},
        output: %{
          rows: [
            %{
              event: "checkout",
              ts: "2026-03-01T10:00:00.000Z",
              uuid: "0195a8e0-4a7b-7c3d-8e9f-0a1b2c3d4e5f",
              distinct_id: "u_42",
              properties: %{"amount" => 49}
            }
          ],
          dropped: 0,
          sampled_out: 0,
          seq: 1
        },
        note: "only checkout events"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: {:ok, %{env_id: opts[:target].env_id, event: input.event, user: input.user}}
end
