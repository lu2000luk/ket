defmodule Ket.Ops.Environments.Behaviour do
  @moduledoc false
  # the behaviour switches (Ket.Tenancy.EnvBehaviour) in the environment Ops' schemas
  alias OpenApiSpex.Schema

  @docs %{
    confirm_changes:
      "agents and MCP clients confirm every change, scratch writes need confirm, the dashboard asks before deploys and flag changes",
    production_warnings: "the dashboard and MCP confirmations mark the environment as production",
    agent_auto_mode: "the agent may run in auto mode (no approval per change)",
    deploy_elsewhere_first:
      "the agent deploys a version here only after a deploy to a non-production environment",
    bridge_read_only: "the local dev bridge only reads",
    lock_secret_redaction: "PII redaction of secrets cannot be turned off"
  }

  @doc false
  def schema(:output),
    do: %Schema{
      type: :object,
      description:
        "the behaviour switches in effect: the ones set on the environment over its kind's defaults",
      properties: Map.new(@docs, fn {k, d} -> {k, %Schema{type: :boolean, description: d}} end)
    }

  def schema(:input),
    do: %Schema{
      type: :object,
      description:
        "behaviour switches to set (production defaults to the strict values, every other kind to the relaxed ones); null falls back to the kind's",
      properties:
        Map.new(@docs, fn {k, d} ->
          {k, %Schema{type: :boolean, nullable: true, description: d}}
        end),
      additionalProperties: false
    }

  @doc false
  # the stored switches after `patch` (string keys); an invalid_input error otherwise
  def merge(old, patch) do
    case Ket.Tenancy.merge_env_behaviour(old, patch) do
      {:ok, m} -> {:ok, m}
      {:error, why} -> {:error, Ket.Error.new(:invalid_input, why)}
    end
  end
end

defmodule Ket.Ops.Environments.Create do
  @moduledoc "Op `environments.create` (07 §3.10)."

  alias Ket.Ops.Environments.Behaviour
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
        retention_days: %Schema{type: :integer, minimum: 1, description: "Default 365"},
        behaviour: Behaviour.schema(:input)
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
        behaviour: Ket.Ops.Environments.Behaviour.schema(:output),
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
    # never `identity_secrets` or the raw `settings`; `behaviour` the switches in effect
    def render(env),
      do: env |> Map.take(@fields) |> Map.put(:behaviour, Ket.Tenancy.env_behaviour(env))
  end

  use Ket.Op,
    name: "environments.create",
    summary: "Create an environment in a project",
    description: """
    Creates an environment (production, staging, development or custom) in a project. The slug is unique per
    project and may use lowercase letters, digits and dashes. Data never crosses environments. behaviour sets the
    switches the kind implies (confirm_changes, production_warnings, agent_auto_mode, deploy_elsewhere_first,
    bridge_read_only, lock_secret_redaction); unset ones follow the kind (production strict, the rest relaxed).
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
          behaviour: Ket.Tenancy.env_behaviour(%{kind: :staging}),
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "a staging environment"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = Ket.Op.params(input)

    # the project comes from the resolved target, not from the input id
    with {:ok, behaviour} <- Behaviour.merge(%{}, params[:behaviour] || %{}),
         {:ok, env} <-
           Ket.Tenancy.create_environment(
             Map.merge(params, %{project_id: opts[:target].project_id, behaviour: behaviour})
           ) do
      out = Output.render(env)
      # in the Op's transaction: the org event commits with the environment (OD-84)
      :ok = Ket.Webhooks.enqueue_org("environment.created", opts[:target].org_id, actor, out)
      {:ok, out}
    end
  end
end
