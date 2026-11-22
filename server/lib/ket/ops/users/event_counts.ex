defmodule Ket.Ops.Users.EventCounts do
  @moduledoc "Op `users.event_counts` (02 §9, §15): what a user did, per event and per day."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersEventCountsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`); merged ids resolve"},
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 1100,
          default: 90,
          description: "look-back window"
        }
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersEventCountsOutput",
      type: :object,
      properties: %{
        events: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              event: %Schema{type: :string},
              count: %Schema{type: :integer},
              last_day: %Schema{type: :string, format: :date}
            }
          }
        },
        daily: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              day: %Schema{type: :string, format: :date},
              count: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "users.event_counts",
    summary: "Count a user's events",
    description: """
    Counts one end user's events (a `usr_` id; merged identities included) over the last `days` days (default
    90): `events` per event name with the last day it happened, most frequent first (at most 1000), and `daily`
    all events per day, oldest first (days without events are left out). Bot events are included.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/event_counts"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          days: 30
        },
        output: %{
          events: [%{event: "checkout", count: 4, last_day: "2026-03-01"}],
          daily: [%{day: "2026-03-01", count: 4}]
        },
        note: "a month of activity"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      Read.event_counts(
        opts[:target].env_id,
        input.user_id,
        Schemas.read_opts(opts, days: input.days, op: "users.event_counts")
      )
end
