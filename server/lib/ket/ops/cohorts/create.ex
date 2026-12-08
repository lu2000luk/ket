defmodule Ket.Ops.Cohorts.Create do
  @moduledoc "Op `cohorts.create` (02 §10.6, §15)."

  alias Ket.Ops.Cohorts.Cohort
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Cohorts.Cohort

    OpenApiSpex.schema(%{
      title: "CohortsCreateInput",
      type: :object,
      properties:
        %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 1000},
          kind: %Schema{type: :string, enum: ["dynamic", "static"], default: "dynamic"},
          definition: Cohort.definition_schema()
        }
        |> Map.merge(Cohort.flag_properties()),
      required: [:project_id, :name, :definition],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.create",
    summary: "Create a cohort",
    description: """
    Creates a cohort of the project. A dynamic cohort's rules (user properties, behavior such as "did event N
    times in the last D days", nested cohorts) are re-evaluated every 15 minutes in every environment; a static
    cohort is a list of app user ids or distinct ids. Members are materialized in the background (cohorts.get shows
    each environment's last materialization); insight queries filter on it with
    {"scope": "cohort", "op": "in"|"nin", "value": "coh_..."}. With emit_events, users who enter or leave a dynamic
    cohort get $cohort_entered / $cohort_exited events (journey triggers); key names it for those and for script
    hooks. Every project also has seven built-in lifecycle cohorts ($new, $activated, $engaged, $at_risk, $dormant,
    $resurrected, $churned) that set the $lifecycle user property.
    """,
    permission: "cohorts:write",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:post, "/api/v1/projects/:project_id/cohorts"},
    risk: :write,
    toolset: :cohorts,
    undo: {:inverse, "cohorts.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Power users",
          definition: %{
            match: "all",
            rules: [%{scope: "behavior", event: "report_run", op: "gte", value: 5, days: 30}]
          }
        },
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Power users",
          description: nil,
          kind: "dynamic",
          key: nil,
          emit_events: false,
          definition: %{
            match: "all",
            rules: [%{scope: "behavior", event: "report_run", op: "gte", value: 5, days: 30}]
          },
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "ran a report at least 5 times in the last 30 days"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.delete(:project_id)
      |> Map.update(:kind, :dynamic, &String.to_existing_atom/1)

    with {:ok, c} <- Ket.Cohorts.create(opts[:target].project_id, attrs) do
      changes = %{
        name: [nil, c.name],
        kind: [nil, c.kind],
        definition: [nil, Cohort.summary(c.definition)]
      }

      {:ok, Cohort.render(c), changes}
    end
  end
end
