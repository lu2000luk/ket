defmodule Ket.Ops.Environments.Create do
  @moduledoc "Op `environments.create` (07 §3.10)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        slug: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9-]*$", maxLength: 63},
        name: %Schema{type: :string, minLength: 1},
        kind: %Schema{type: :string, enum: ["production", "staging", "development", "custom"]},
        retention_days: %Schema{type: :integer, minimum: 1, description: "Default 365"}
      },
      required: [:project_id, :slug, :name, :kind],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "Environment",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        slug: %Schema{type: :string},
        name: %Schema{type: :string},
        kind: %Schema{type: :string, enum: ["production", "staging", "development", "custom"]},
        config_version: %Schema{type: :integer},
        retention_days: %Schema{type: :integer},
        identity_link_env_id: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "environments.create",
    summary: "Create an environment in a project",
    description: """
    Creates an environment (production, staging, development or custom) in a project. The slug is unique per
    project and may use lowercase letters, digits and dashes. Data never crosses environments.
    """,
    permission: "projects:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/environments"},
    risk: :write,
    toolset: :projects,
    undo: :soft_delete,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "staging",
          name: "Staging",
          kind: "staging"
        },
        note: "a staging environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # the project comes from the resolved target, not from the input id
    Ket.Tenancy.create_environment(
      Map.put(Ket.Op.params(input), :project_id, opts[:target].project_id)
    )
  end
end
