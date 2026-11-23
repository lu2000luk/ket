defmodule Ket.Ops.Releases.List do
  @moduledoc "Op `releases.list` (06 §2.7.3): a project's releases with their recent deploys."

  alias Ket.Crashes.Releases
  alias Ket.Ops.Page
  alias Ket.Ops.Releases.ReleaseView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          query: %Schema{type: :string, maxLength: 200, description: "version substring"},
          version: %Schema{type: :string, maxLength: 200, description: "exact version"}
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesListOutput",
      type: :object,
      properties: %{
        releases: %Schema{type: :array, items: ReleaseView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "releases.list",
    summary: "List releases",
    description: """
    Lists the project's releases, most recently first seen first, each with its 20 newest deploy markers (any
    environment). query filters by a version substring, version by an exact version. Paged with limit/after. For crash-free rates and adoption
    per release use release_health.get.
    """,
    permission: "releases:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/releases"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{releases: [ReleaseView.example()], next: nil},
        note: "the newest release"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Releases.list(opts[:target].project_id, Ket.Op.params(input)) do
      deploys = Releases.deploys(Enum.map(rows, & &1.id))
      {:ok, %{releases: Enum.map(rows, &ReleaseView.view(&1, deploys[&1.id] || [])), next: next}}
    end
  end
end
