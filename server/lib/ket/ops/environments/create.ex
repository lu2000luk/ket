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

    @fields [
      :id,
      :project_id,
      :slug,
      :name,
      :kind,
      :config_version,
      :retention_days,
      :identity_link_env_id,
      :inserted_at,
      :updated_at
    ]

    @doc false
    # never `identity_secrets` or the raw `settings`
    def render(env), do: Map.take(env, @fields)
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
        output: %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "staging",
          name: "Staging",
          kind: "staging",
          config_version: 0,
          retention_days: 365,
          identity_link_env_id: nil,
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "a staging environment"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    # the project comes from the resolved target, not from the input id
    with {:ok, env} <-
           Ket.Tenancy.create_environment(
             Map.put(Ket.Op.params(input), :project_id, opts[:target].project_id)
           ) do
      out = Output.render(env)
      # in the Op's transaction: the org event commits with the environment (OD-84)
      :ok = Ket.Webhooks.enqueue_org("environment.created", opts[:target].org_id, actor, out)
      {:ok, out}
    end
  end
end
