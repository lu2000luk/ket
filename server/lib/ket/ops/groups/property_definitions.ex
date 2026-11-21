defmodule Ket.Ops.Groups.PropertyDefinitions do
  @moduledoc "Op `groups.property_definitions` (07 §3.3): the property keys of a group type."

  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsPropertyDefinitionsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        group_type: %Schema{type: :string, minLength: 1, maxLength: 64}
      },
      required: [:env_id, :group_type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupPropertyDefinitions",
      type: :array,
      items: %Schema{
        type: :object,
        properties: %{
          key: %Schema{type: :string},
          type: %Schema{
            type: :string,
            description: "bool, int, float, string, array, object or datetime"
          },
          groups: %Schema{type: :integer, description: "groups whose current value is set"}
        }
      }
    })
  end

  use Ket.Op,
    name: "groups.property_definitions",
    summary: "List a group type's properties",
    description: """
    Lists the property keys set on groups of one type in the environment (by key, at most 1000), each with the
    value type of its latest write and how many groups currently have it. Use a key as `prop` of a group
    filter or breakdown (`group_type` set) in `insights.query`, or in `groups.list` `properties`.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/group_types/:group_type/properties"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", group_type: "company"},
        output: [
          %{key: "plan", type: "string", groups: 38},
          %{key: "seats", type: "int", groups: 35}
        ],
        note: "company properties"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    Ket.Groups.property_definitions(target.env_id, target.project_id, input.group_type,
      conn: opts[:conn],
      database: Query.database()
    )
  end
end
