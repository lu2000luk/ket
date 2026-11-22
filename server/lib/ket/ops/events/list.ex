defmodule Ket.Ops.Events.List do
  @moduledoc "Op `events.list` (08 §2.5 `/events/explore`): one page of raw events, newest first."

  alias Ket.Ops.Users.Schemas
  alias Ket.Users.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        events: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: "only these event names"
        },
        filters:
          Schemas.filters("insight filters (event, user, cohort or group scope), all must match"),
        user_id: %Schema{type: :string, description: "only this user's events (`usr_...`)"},
        uuid: %Schema{
          type: :string,
          pattern:
            "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
          description: "only the event with this uuid (all retention)"
        },
        session_id: %Schema{
          type: :string,
          pattern:
            "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
          description: "only this session's events (all retention)"
        },
        since: %Schema{
          type: :string,
          format: :"date-time",
          description: "inclusive; default 30 days ago"
        },
        until: %Schema{type: :string, format: :"date-time", description: "exclusive"},
        include_bots: %Schema{type: :boolean, default: false},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, maxLength: 512, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsListOutput",
      type: :object,
      properties: %{
        events: %Schema{type: :array, items: Schemas.event_row()},
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "events.list",
    summary: "List raw events",
    description: """
    Lists the environment's stored events, newest first: name, time, distinct id, canonical `usr_` id, session,
    properties and the device, location and page context. `events` keeps only those names, `filters` any insight
    filter (event, user, cohort or group scope; all must match), `user_id` one user's events (merged identities
    included), `uuid` one event, `session_id` one session's events, `since` (default 30 days ago) / `until` bound the time, `include_bots` adds events flagged as
    bots. `limit` per page (default 100, at most 1000); pass `next` as `after` for the following page (null at
    the end). Live events: events.tail. Without pii:read, PII-tagged property values are "[pii]".
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/events/search"},
    risk: :read,
    toolset: :events,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          events: ["checkout"],
          filters: [%{scope: "event", prop: "plan", op: "eq", value: "pro"}],
          limit: 50
        },
        output: %{events: [Schemas.example_event()], next: nil},
        note: "recent pro checkouts"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    Read.events(
      opts[:target].env_id,
      Schemas.read_opts(opts,
        user_id: input.user_id,
        uuid: input.uuid,
        session_id: input.session_id,
        events: input.events,
        filters: input.filters,
        since: input.since,
        until: input.until,
        include_bots: input.include_bots,
        limit: input.limit,
        after: input.after,
        group_types: Ket.Groups.type_indexes(opts[:target].project_id),
        op: "events.list"
      )
    )
  end
end
