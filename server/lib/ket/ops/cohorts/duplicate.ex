defmodule Ket.Ops.Cohorts.Duplicate do
  @moduledoc "Op `cohorts.duplicate` (02 §10.6, added): a copy of a cohort's definition under a new name."

  alias Ket.Ops.Cohorts.Cohort
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Cohorts.Cohort

    OpenApiSpex.schema(%{
      title: "CohortsDuplicateInput",
      type: :object,
      properties:
        Map.merge(Cohort.project_properties(), %{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 1000}
        }),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.duplicate",
    summary: "Duplicate a cohort",
    description: """
    Creates a new cohort with the same kind, definition and description as an existing one (name defaults to
    "<name> (copy)"). It is materialized in every environment in the background, like cohorts.create.
    """,
    permission: "cohorts:write",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:post, "/api/v1/projects/:project_id/cohorts/:id/duplicate"},
    risk: :write,
    toolset: :cohorts,
    undo: {:inverse, "cohorts.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "coh_01h455vb4pex5vsknk084sn02q",
          name: "Power users v2"
        },
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02r",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Power users v2",
          description: nil,
          kind: "dynamic",
          definition: %{
            match: "all",
            rules: [%{scope: "behavior", event: "report_run", op: "gte", value: 5, days: 30}]
          },
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "copy to edit"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take([:name, :description])

    with {:ok, c} <- Ket.Cohorts.duplicate(opts[:target].project_id, input.id, attrs) do
      {:ok, Cohort.render(c), %{name: [nil, c.name], duplicated_from: [nil, input.id]}}
    end
  end
end
