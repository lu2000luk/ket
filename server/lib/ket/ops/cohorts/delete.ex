defmodule Ket.Ops.Cohorts.Delete do
  @moduledoc "Op `cohorts.delete` (02 §15)."

  alias Ket.Ops.Cohorts.Cohort

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Cohorts.Cohort

    OpenApiSpex.schema(%{
      title: "CohortsDeleteInput",
      type: :object,
      properties: Cohort.project_properties(),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.delete",
    summary: "Delete a cohort",
    description: """
    Deletes a cohort; its members are removed from every environment in the background, after which insight filters
    on it match nobody. A cohort that another cohort uses as a rule cannot be deleted (conflict).
    """,
    permission: "cohorts:write",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:delete, "/api/v1/projects/:project_id/cohorts/:id"},
    risk: :destructive,
    toolset: :cohorts,
    undo: :soft_delete,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "coh_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Power users",
          description: nil,
          kind: "dynamic",
          definition: %{
            match: "all",
            rules: [%{scope: "behavior", event: "report_run", op: "gte", value: 5, days: 30}]
          },
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Ket.Cohorts.delete(opts[:target].project_id, input.id),
         do: {:ok, Cohort.render(c, false), %{deleted_at: [nil, c.deleted_at]}}
  end
end
