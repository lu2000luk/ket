defmodule Ket.Ops.Surveys.Update do
  @moduledoc "Op `surveys.update` (06 §3.5, §7): change a survey's definition or archive it."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.{Item, Kit, Question, Ui}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{type: :string, description: "`srv_` id or key"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000, nullable: true},
        questions: %Schema{type: :array, minItems: 1, maxItems: 20, items: Question.schema()},
        ui: Ui.input(),
        archived: %Schema{type: :boolean, description: "archived surveys are never served"}
      },
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.update",
    summary: "Change a survey",
    description: """
    Changes a survey's name, description (null clears it), questions (replaced whole, same rules as
    surveys.create, custom:<name> kit types included) or archived flag (an archived survey is never served; its
    responses stay); ui {template, kit} picks UI Kit items (uik_ id or path) that render it (null: the environment's
    survey / survey_kit bindings). The key cannot change. Stored responses keep the answers and the sentiment label and score they were given.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/projects/:project_id/surveys/:id"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "nps-q4", name: "NPS (Q4)"},
        output: Item.example(%{name: "NPS (Q4)"}),
        note: "rename"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "nps-q4",
          ui: %{template: "ui/survey/calm-nps", kit: "ui/survey_kit/rounded"}
        },
        output:
          Item.example(%{
            ui: %{
              "template" => "uik_01h455vb4pex5vsknk084sn02q",
              "kit" => "uik_01h455vb4pex5vsknk084sn03r"
            }
          }),
        note: "render it with a UI Kit template and input kit"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, [:description, :ui]))

    pid = opts[:target].project_id

    with {:ok, cur} <- Surveys.get(pid, input.id),
         {:ok, attrs} <- Kit.prepare(pid, attrs, cur.ui),
         {:ok, {old, new}} <- Surveys.update(pid, input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [field(old, k), field(new, k)]} end)
      {:ok, Surveys.render(new), changes}
    end
  end

  defp field(s, :archived), do: s.archived_at != nil
  defp field(s, k), do: Map.get(s, k)
end
