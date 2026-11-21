defmodule Ket.Ops.Groups.OfUser do
  @moduledoc "Op `groups.of_user` (07 §3.3): the groups of one user."

  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsOfUserInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "User id (`usr_...`)"}
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsOfUserOutput",
      type: :object,
      properties: %{
        groups: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              group_type: %Schema{type: :string},
              group_key: %Schema{type: :string},
              last_seen: %Schema{type: :string, format: :"date-time"},
              event_count: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "groups.of_user",
    summary: "List a user's groups",
    description: """
    Lists the groups (type and key) a user's non-bot events named, with the user's last event time and event
    count in each, most recent first (at most 1000). The user's merged identities are included, so any of
    their `usr_` ids gives the same answer.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/groups"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          groups: [
            %{
              group_type: "company",
              group_key: "acme",
              event_count: 40,
              last_seen: "2026-03-01T10:00:00.000Z"
            }
          ]
        },
        note: "a user's companies and teams"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    Ket.Groups.of_user(target.env_id, target.project_id, input.user_id,
      conn: opts[:conn],
      canon_fn: opts[:canon_fn] || "ket_canon",
      database: Query.database()
    )
  end
end
