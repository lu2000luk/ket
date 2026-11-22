defmodule Ket.Ops.Groups.UpdateType do
  @moduledoc "Op `groups.update_type` (02 §2.3 [added]): a group type's display names."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsUpdateTypeInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        group_type: %Schema{type: :string, minLength: 1, maxLength: 64},
        display_name: %Schema{type: :string, maxLength: 64, description: "empty string clears"},
        display_name_plural: %Schema{
          type: :string,
          maxLength: 64,
          description: "empty string clears"
        }
      },
      required: [:project_id, :group_type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupType",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        index: %Schema{type: :integer},
        display_name: %Schema{type: :string, nullable: true},
        display_name_plural: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "groups.update_type",
    summary: "Create a group type or set its display names",
    description: """
    Sets the dashboard labels of a group type (for example `company` shown as "Organization" /
    "Organizations"). The type's name, which events use in `groups` and `group()`, never changes. Fields not
    passed are kept; an empty string clears one. An unknown type is created (it takes the lowest free index;
    invalid_input with reason group_type_limit past 5 types): public-key (browser, mobile) events only use existing
    types, so an app without a secret-key or verified event defines its types here first.
    """,
    permission: "users:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/projects/:project_id/group_types/:group_type"},
    risk: :write,
    toolset: :users,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          group_type: "company",
          display_name: "Organization",
          display_name_plural: "Organizations"
        },
        output: %{
          name: "company",
          index: 0,
          display_name: "Organization",
          display_name_plural: "Organizations"
        },
        note: "set the labels"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take([:display_name, :display_name_plural])

    with {:ok, old, t} <-
           Ket.Groups.update_type(opts[:target].project_id, input.group_type, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(t, k)]} end)

      {:ok,
       %{
         name: t.name,
         index: t.type_index,
         display_name: t.display_name,
         display_name_plural: t.display_name_plural
       }, changes}
    end
  end
end
