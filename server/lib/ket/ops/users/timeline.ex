defmodule Ket.Ops.Users.Timeline do
  @moduledoc "Op `users.timeline` (02 §15, 07): one user's events, newest first."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersTimelineInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`); merged ids resolve"},
        events: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: "only these event names"
        },
        filters: Schemas.filters("insight filters, all must match"),
        since: %Schema{type: :string, format: :"date-time", description: "inclusive"},
        until: %Schema{type: :string, format: :"date-time", description: "exclusive"},
        include_bots: %Schema{type: :boolean, default: false},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, maxLength: 512, description: "`next` of the previous page"}
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersTimelineOutput",
      type: :object,
      properties: %{
        events: %Schema{type: :array, items: Schemas.event_row()},
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "users.timeline",
    summary: "List a user's events",
    description: """
    Lists one end user's events (a `usr_` id; merged identities included), newest first: name, time, distinct
    id, session, properties and the device, location and page context. `events` keeps only those names,
    `filters` any insight filter (event, user, cohort or group scope), `since` / `until` bound the time (default:
    the whole retention), `include_bots` adds events flagged as bots. `limit` per page (default 100, at most
    1000); pass `next` as `after` for the following page (null at the end). Without pii:read, PII-tagged property
    values are "[pii]".
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/timeline"},
    risk: :read,
    toolset: :users,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{events: [Schemas.example_event()], next: nil},
        note: "a user's latest events"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    Read.events(
      opts[:target].env_id,
      Schemas.read_opts(opts,
        user_id: input.user_id,
        events: input.events,
        filters: input.filters,
        since: input.since,
        until: input.until,
        include_bots: input.include_bots,
        limit: input.limit,
        after: input.after,
        group_types: Ket.Groups.type_indexes(opts[:target].project_id),
        op: "users.timeline"
      )
    )
  end
end
