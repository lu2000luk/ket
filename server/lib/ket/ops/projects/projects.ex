defmodule Ket.Ops.Projects.Output do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Project",
    type: :object,
    properties: %{
      id: %Schema{type: :string},
      org_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      name: %Schema{type: :string},
      timezone: %Schema{type: :string, description: "IANA zone of day boundaries in insights"},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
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

  defp zone(nil), do: :ok

  defp zone(tz) do
    case DateTime.now(tz) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "unknown timezone #{inspect(tz)}")}
    end
  end
end
