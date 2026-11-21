defmodule Ket.Ops.Groups.ListTypes do
  @moduledoc "Op `groups.list_types` (02 §2.3, 07 §3.3): the project's group types."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsListTypesInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsListTypesOutput",
      type: :object,
      properties: %{
        group_types: %Schema{
          type: :array,
          description: "at most 5, so never paged",
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              index: %Schema{
                type: :integer,
                description: "0..4, the `group_<index>` events column"
              },
              display_name: %Schema{type: :string, nullable: true},
              display_name_plural: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "groups.list_types",
    summary: "List the project's group types",
    description: """
    Lists the group types (for example `company`) of the environment's project with their index and display names (`groups.update_type`). A type is
    registered the first time an event names it in `groups` or a `group()` call; a project has at most 5.
    Use a name as `aggregation_group_type` or as a filter's or breakdown's `group_type` in `insights.query`.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/group_types"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          group_types: [
            %{
              name: "company",
              index: 0,
              display_name: "Company",
              display_name_plural: "Companies"
            }
          ]
        },
        note: "all group types"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    types = Ket.Groups.list_types(opts[:target].project_id)

    {:ok,
     %{
       group_types:
         for(
           t <- types,
           do: %{
             name: t.name,
             index: t.type_index,
             display_name: t.display_name,
             display_name_plural: t.display_name_plural
           }
         )
     }}
  end
end
