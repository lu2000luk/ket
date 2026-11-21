defmodule Ket.Ops.Cohorts.List do
  @moduledoc "Op `cohorts.list` (02 §15)."

  alias Ket.Ops.Cohorts.Cohort
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsListInput",
      type: :object,
      properties: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.list",
    summary: "List cohorts",
    description: """
    Lists the project's cohorts, oldest first. Static cohorts show `id_count` instead of their id list
    (cohorts.get returns it).
    """,
    permission: "cohorts:read",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:get, "/api/v1/projects/:project_id/cohorts"},
    risk: :read,
    toolset: :cohorts,
    examples: [%{input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"}, note: "all cohorts"}]

  @impl true
  def run(_actor, _input, opts) do
    cohorts = Enum.map(Ket.Cohorts.list(opts[:target].project_id), &Cohort.render(&1, false))
    {:ok, %{cohorts: cohorts}}
  end
end
