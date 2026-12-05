defmodule Ket.Ops.Cohorts.Update do
  @moduledoc "Op `cohorts.update` (02 §15)."

  alias Ket.Ops.Cohorts.Cohort
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Cohorts.Cohort

    OpenApiSpex.schema(%{
      title: "CohortsUpdateInput",
      type: :object,
      properties:
        Map.merge(Cohort.project_properties(), %{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: %Schema{type: :string, maxLength: 1000},
          definition: Cohort.definition_schema()
        })
        |> Map.merge(Cohort.flag_properties())
        |> Map.update!(:key, &%{&1 | nullable: true}),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.update",
    summary: "Update a cohort",
    description: """
    Changes a cohort's name, description, definition, key or emit_events (the kind is fixed, as is a built-in
    lifecycle cohort's $ key); fields not passed are kept, key null removes the key. A new definition is materialized again in every
    environment in the background.
    """,
    permission: "cohorts:write",
    scope: :project,
    input: Input,
    output: Cohort,
    http: {:patch, "/api/v1/projects/:project_id/cohorts/:id"},
    risk: :write,
    toolset: :cohorts,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "coh_01h455vb4pex5vsknk084sn02q",
          name: "Power users (EU)"
        },
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Power users (EU)",
          description: nil,
          kind: "dynamic",
          definition: %{
            match: "all",
            rules: [%{scope: "behavior", event: "report_run", op: "gte", value: 5, days: 30}]
          },
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project_id = opts[:target].project_id

    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, [:key]))

    with {:ok, old} <- Ket.Cohorts.get(project_id, input.id),
         {:ok, c} <- Ket.Cohorts.update(project_id, input.id, attrs) do
      changes =
        Map.new(attrs, fn {k, _} ->
          {k, Enum.map([Map.get(old, k), Map.get(c, k)], &Cohort.summary/1)}
        end)

      {:ok, Cohort.render(c), changes}
    end
  end
end
