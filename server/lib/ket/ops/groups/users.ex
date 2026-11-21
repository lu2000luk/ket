defmodule Ket.Ops.Groups.Users do
  @moduledoc "Op `groups.users` (07 §3.3): the users of one group."

  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsUsersInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        group_type: %Schema{type: :string, minLength: 1, maxLength: 64},
        group_key: %Schema{type: :string, minLength: 1, maxLength: 200},
        limit: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 100},
        after: %Schema{type: :string, description: "`next` of the previous page"}
      },
      required: [:env_id, :group_type, :group_key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsUsersOutput",
      type: :object,
      properties: %{
        users: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              user_id: %Schema{type: :string},
              last_seen: %Schema{type: :string, format: :"date-time"},
              event_count: %Schema{type: :integer}
            }
          }
        },
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "groups.users",
    summary: "List a group's users",
    description: """
    Lists the users with non-bot events in one group (for example the company `acme`) as canonical `usr_` ids
    (merged identities count once), with their last event time and event count in the group, in id order,
    `limit` per page (default 100); pass `next` as `after` for the following page (null at the end).
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/groups/:group_type/:group_key/users"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          group_type: "company",
          group_key: "acme"
        },
        output: %{
          users: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              event_count: 40,
              last_seen: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "the users of acme"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    Ket.Groups.users(target.env_id, target.project_id, input.group_type, input.group_key,
      limit: input.limit,
      after: input.after,
      conn: opts[:conn],
      canon_fn: opts[:canon_fn] || "ket_canon",
      database: Query.database()
    )
  end
end
