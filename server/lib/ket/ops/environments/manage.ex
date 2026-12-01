defmodule Ket.Ops.Environments.Example do
  @moduledoc false
  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "env_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "production",
          name: "Production",
          kind: "production",
          config_version: 3,
          retention_days: 365,
          identity_link_env_id: nil,
          behaviour: Ket.Tenancy.env_behaviour(%{kind: :production}),
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Environments.List do
  @moduledoc "Op `environments.list` (08 §2.5 `/settings/environments`)."
  alias Ket.Ops.Environments.Create.Output, as: Env
  alias Ket.Ops.Environments.Example
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentsListOutput",
      type: :object,
      properties: %{environments: %Schema{type: :array, items: Env}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "environments.list",
    summary: "List the environments of a project",
    description: """
    The live environments of a project by slug: kind, retention, config version and the read-only identity link
    (`identity_link_env_id`). Paged with `limit`/`after`.
    """,
    permission: "projects:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/environments"},
    risk: :read,
    toolset: :projects,
    core: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{environments: [Example.example()], next: nil},
        note: "one environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    rows = Ket.Tenancy.list_environments(opts[:target].project_id)

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(rows, & &1.slug, input.limit, input.after),
         do: {:ok, %{environments: Enum.map(page, &Env.render/1), next: next}}
  end
end

defmodule Ket.Ops.Environments.Get do
  @moduledoc "Op `environments.get` (08 §2.5 `/settings/environments`)."
  alias Ket.Ops.Environments.Create.Output, as: Env
  alias Ket.Ops.Environments.Example, as: EnvList
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentGetInput",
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
      title: "EnvironmentDetail",
      type: :object,
      properties:
        Map.merge(Env.schema().properties, %{
          require_approval: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description:
              "permissions whose changes wait for a second member (environments.protection_update)"
          }
        })
    })

    @doc false
    def render(env),
      do:
        env
        |> Env.render()
        |> Map.put(:require_approval, List.wrap((env.settings || %{})["require_approval"]))
  end

  use Ket.Op,
    name: "environments.get",
    summary: "Get an environment",
    description: """
    One environment: kind, retention, config version, the read-only identity link and the protection gate
    (`require_approval`). Never the identity secrets (environments.identity_get lists their kids).
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id"},
    risk: :read,
    toolset: :projects,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: EnvList.example(%{require_approval: ["scripts:deploy"]}),
        note: "a protected production environment"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Output.render(opts[:target].env)}
end

defmodule Ket.Ops.Environments.Update do
  @moduledoc "Op `environments.update` (08 §2.5 `/settings/environments`)."
  alias Ket.Compliance.Retention
  alias Ket.Ops.Environments.Create.Output, as: Env
  alias Ket.Ops.Environments.Example, as: EnvList
  alias Ket.Ops.Orgs.Update, as: OrgUpdate
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        kind: %Schema{type: :string, enum: ["production", "staging", "development", "custom"]},
        retention_days: %Schema{
          type: :integer,
          minimum: 1,
          description: "days raw events are kept"
        },
        behaviour: Ket.Ops.Environments.Behaviour.schema(:input)
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "environments.update",
    summary: "Rename an environment, change its kind, behaviour or retention",
    description: """
    Changes an environment's display name, kind (production, staging, development, custom), behaviour switches
    and/or raw event retention in days. The kind sets the default of each switch (production strict, the rest
    relaxed); behaviour sets switches explicitly (confirm_changes, production_warnings, agent_auto_mode,
    deploy_elsewhere_first, bridge_read_only, lock_secret_redaction; null returns one to the kind's value). A shorter
    retention drops older data at the next cleanup. The slug stays. Needs project admin.
    """,
    permission: "projects:admin",
    scope: :environment,
    input: Input,
    output: Env,
    http: {:patch, "/api/v1/environments/:env_id"},
    risk: :write,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", retention_days: 730},
        output: EnvList.example(%{retention_days: 730}),
        note: "keep two years"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env
    params = Ket.Op.params(input)
    attrs = Map.take(params, [:name, :kind, :retention_days])

    with {:ok, attrs} <- behaviour(env, attrs, params[:behaviour]),
         {:ok, updated} <- Ket.Tenancy.update_environment(env, attrs) do
      # 06 §5.5.2: a shorter events retention deletes the older rows at the next daily window
      if updated.retention_days != env.retention_days,
        do:
          Retention.env_retention_changed(
            updated,
            env.retention_days,
            updated.retention_days
          )

      {:ok, Env.render(updated), OrgUpdate.changes(env, updated, Map.keys(attrs))}
    end
  end

  defp behaviour(_env, attrs, nil), do: {:ok, attrs}

  defp behaviour(env, attrs, patch) do
    with {:ok, m} <- Ket.Ops.Environments.Behaviour.merge(env.behaviour, patch),
         do: {:ok, Map.put(attrs, :behaviour, m)}
  end
end
