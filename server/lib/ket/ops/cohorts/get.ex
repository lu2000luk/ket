defmodule Ket.Ops.Cohorts.Get do
  @moduledoc "Op `cohorts.get` (02 §15)."

  alias Ket.Ops.Cohorts.Cohort

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Cohorts.Cohort

    OpenApiSpex.schema(%{
      title: "CohortsGetInput",
      type: :object,
      properties: Cohort.project_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.get",
    summary: "Get a cohort",
    description: """
    Returns a cohort with its full definition and, per environment, its materialization: version, size (members),
    materialized_at (the members readers see are from then), attempted_at and last_error of the latest run.
    """,
    permission: "cohorts:read",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:get, "/api/v1/projects/:project_id/cohorts/:id"},
    risk: :read,
    toolset: :cohorts,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "coh_01h455vb4pex5vsknk084sn02q"
        },
        note: "a cohort and its materializations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Ket.Cohorts.get(opts[:target].project_id, input.id) do
      states = Enum.map(Ket.Cohorts.states(c.id), &Cohort.render_state/1)
      {:ok, Map.put(Cohort.render(c), :materializations, states)}
    end
  end
end
