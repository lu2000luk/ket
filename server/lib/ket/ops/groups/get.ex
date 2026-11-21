defmodule Ket.Ops.Groups.Get do
  @moduledoc "Op `groups.get` (07 §3.3): one group's properties."

  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GroupsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        group_type: %Schema{type: :string, minLength: 1, maxLength: 64},
        group_key: %Schema{type: :string, minLength: 1, maxLength: 200}
      },
      required: [:env_id, :group_type, :group_key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "Group",
      type: :object,
      properties: %{
        group_type: %Schema{type: :string},
        group_type_index: %Schema{type: :integer},
        group_key: %Schema{type: :string},
        properties: %Schema{type: :object, additionalProperties: true}
      }
    })
  end

  use Ket.Op,
    name: "groups.get",
    summary: "Read a group's properties",
    description: """
    Reads one group (for example the company `acme`) in the environment: its current properties, as set by
    `group(type, key, props)` (`$groupidentify` events). not_found for an unknown group type or a group that has
    no properties.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/groups/:group_type/:group_key"},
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
          group_type: "company",
          group_type_index: 0,
          group_key: "acme",
          properties: %{"plan" => "enterprise", "seats" => 120}
        },
        note: "the company acme"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    Ket.Groups.get(
      target.env_id,
      target.project_id,
      input.group_type,
      input.group_key,
      Keyword.take(opts, [:conn]) ++
        [database: Query.database()]
    )
  end
end
