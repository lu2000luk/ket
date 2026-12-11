defmodule Ket.Ops.Projects.Output do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Project",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
      slug: %Schema{type: :string, description: "unique in the org; part of the git clone URL"},
      name: %Schema{type: :string, description: "display name"},
      timezone: %Schema{type: :string, description: "IANA zone of day boundaries in insights"},
      inserted_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when it was created"
      },
      updated_at: %Schema{type: :string, format: :"date-time", description: "last change"}
    }
  })

  @doc false
  def render(p),
    do: Map.take(p, [:id, :org_id, :slug, :name, :timezone, :inserted_at, :updated_at])

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "prj_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          slug: "app",
          name: "App",
          timezone: "UTC",
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Projects.List do
  @moduledoc "Op `projects.list` (08 §2.5 `/:org`)."
  alias Ket.Ops.{Page, Projects.Output}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule ListOutput do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectsListOutput",
      type: :object,
      properties: %{projects: %Schema{type: :array, items: Output}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "projects.list",
    summary: "List the projects of an organization",
    description: """
    The live projects of an organization by slug. Needs read access at the org level (org owner, admin or viewer);
    a plain member sees its projects in `/api/v1/me`. Paged with `limit`/`after`.
    """,
    permission: "projects:read",
    scope: :org,
    input: Input,
    output: ListOutput,
    http: {:get, "/api/v1/orgs/:org_id/projects"},
    risk: :read,
    toolset: :projects,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{projects: [Output.example()], next: nil},
        note: "one project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    rows = Ket.Tenancy.list_projects(opts[:target].org_id)

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(rows, & &1.slug, input.limit, input.after),
         do: {:ok, %{projects: Enum.map(page, &Output.render/1), next: next}}
  end
end

defmodule Ket.Ops.Projects.Get do
  @moduledoc "Op `projects.get` (08 §2.5 `/settings/general`)."
  alias Ket.Ops.Projects.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectGetInput",
      type: :object,
      properties: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "projects.get",
    summary: "Get a project",
    description: "A project's id, slug, name and timezone.",
    permission: "projects:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id"},
    risk: :read,
    toolset: :projects,
    core: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: Output.example(),
        note: "a project"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, opts[:target].project_id |> Ket.Tenancy.get_project() |> Output.render()}
end

defmodule Ket.Ops.Projects.Update do
  @moduledoc "Op `projects.update` (08 §2.5 `/settings/general`)."
  alias Ket.Error
  alias Ket.Ops.Orgs.Update, as: OrgUpdate
  alias Ket.Ops.Projects.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        timezone: %Schema{type: :string, description: "IANA zone, e.g. `Europe/Rome`"}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "projects.update",
    summary: "Rename a project or change its timezone",
    description: """
    Changes a project's display name and/or timezone (an IANA zone such as `Europe/Rome`; insights use it for
    day and week boundaries). The slug stays: it is part of the git clone URL. Needs project admin.
    """,
    permission: "projects:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/projects/:project_id"},
    risk: :write,
    toolset: :projects,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", timezone: "Europe/Rome"},
        output: Output.example(%{timezone: "Europe/Rome"}),
        note: "change the timezone"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    p = Ket.Tenancy.get_project(opts[:target].project_id)
    attrs = input |> Ket.Op.params() |> Map.take([:name, :timezone])

    with :ok <- zone(attrs[:timezone]),
         {:ok, updated} <- Ket.Tenancy.update_project(p, attrs),
         do: {:ok, Output.render(updated), OrgUpdate.changes(p, updated, Map.keys(attrs))}
  end

  @doc false
  # `:ok` for nil or a known IANA zone (projects.create checks it too)
  def zone(nil), do: :ok

  def zone(tz) do
    case DateTime.now(tz) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "unknown timezone #{inspect(tz)}")}
    end
  end
end

defmodule Ket.Ops.Projects.Create do
  @moduledoc "Op `projects.create` (08 §2.5 `/:org`; the quickstart's first project, 30 §6.1)."
  alias Ket.Ops.Environments.Create.Output, as: EnvOutput
  alias Ket.Ops.Projects.{Output, Update}
  alias OpenApiSpex.Schema

  defmodule Example do
    @moduledoc false
    def env(id, slug, name, kind),
      do: %{
        id: id,
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        slug: slug,
        name: name,
        kind: to_string(kind),
        config_version: 0,
        retention_days: 365,
        identity_link_env_id: nil,
        behaviour: Ket.Tenancy.env_behaviour(%{kind: kind}),
        inserted_at: "2026-03-01T10:00:00.000Z",
        updated_at: "2026-03-01T10:00:00.000Z"
      }
  end

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectCreateInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        slug: %Schema{
          type: :string,
          pattern: "^[a-z0-9][a-z0-9-]*$",
          maxLength: 63,
          description: "unique in the org; part of the git clone URL, never changes"
        },
        name: %Schema{type: :string, minLength: 1, maxLength: 200, description: "display name"},
        timezone: %Schema{
          type: :string,
          description: "IANA zone, e.g. `Europe/Rome`; default UTC"
        },
        environments: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 20,
          description: "default: `dev` (development) and `prod` (production)",
          items: %Schema{
            type: :object,
            properties: %{
              slug: %Schema{
                type: :string,
                pattern: "^[a-z0-9][a-z0-9-]*$",
                maxLength: 63,
                description: "unique in the project"
              },
              name: %Schema{type: :string, minLength: 1, description: "display name"},
              kind: %Schema{
                type: :string,
                enum: ["production", "staging", "development", "custom"],
                description: "sets the default behaviour switches"
              }
            },
            required: [:slug, :name, :kind],
            additionalProperties: false
          }
        }
      },
      required: [:org_id, :slug, :name],
      additionalProperties: false
    })
  end

  defmodule CreateOutput do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ProjectCreateOutput",
      type: :object,
      properties: %{
        project: Output,
        environments: %Schema{type: :array, items: EnvOutput}
      }
    })
  end

  use Ket.Op,
    name: "projects.create",
    summary: "Create a project with its environments",
    description: """
    Creates a project in the organization with its environments in one step: by default `dev` (development) and
    `prod` (production), or the list in environments (slug, name, kind: production, staging, development or
    custom). The slug is unique in the org, uses lowercase letters, digits and dashes, and never changes (it is part
    of the git clone URL). timezone (an IANA zone, default UTC) sets day boundaries in insights. Needs project
    admin at the org level (org owner or admin). More environments later: environments.create.
    """,
    permission: "projects:admin",
    scope: :org,
    input: Input,
    output: CreateOutput,
    http: {:post, "/api/v1/orgs/:org_id/projects"},
    risk: :write,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", slug: "app", name: "App"},
        output: %{
          project: Output.example(),
          environments: [
            Example.env("env_01h455vb4pex5vsknk084sn02q", "dev", "Development", :development),
            Example.env("env_01h455vb4pex5vsknk084sn02r", "prod", "Production", :production)
          ]
        },
        note: "a project with the default dev and prod environments"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = Ket.Op.params(input)
    org_id = opts[:target].org_id

    envs =
      case params[:environments] do
        list when is_list(list) and list != [] -> Enum.map(list, &env_attrs/1)
        _ -> Ket.Tenancy.default_environments()
      end

    attrs =
      params
      |> Map.take([:slug, :name, :timezone])
      |> Map.put(:org_id, org_id)

    with :ok <- Update.zone(attrs[:timezone]),
         {:ok, {project, made}} <- Ket.Tenancy.create_project(attrs, envs) do
      environments = Enum.map(made, &EnvOutput.render/1)

      # in the Op's transaction: the org events commit with the project (OD-84)
      for e <- environments,
          do: :ok = Ket.Webhooks.enqueue_org("environment.created", org_id, actor, e)

      {:ok, %{project: Output.render(project), environments: environments}}
    end
  end

  # the schema checked the fields; Ecto.Enum casts the kind
  defp env_attrs(e) do
    e = Map.new(e, fn {k, v} -> {to_string(k), v} end)
    %{slug: e["slug"], name: e["name"], kind: e["kind"]}
  end
end
