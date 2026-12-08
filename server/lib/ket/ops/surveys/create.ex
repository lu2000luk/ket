defmodule Ket.Ops.Surveys.Create do
  @moduledoc "Op `surveys.create` (06 §3.5, §7): define a survey."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.{Item, Kit, Question, Ui}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        key: %Schema{type: :string, pattern: "^[a-z][a-z0-9_-]{0,63}$"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 2000},
        questions: %Schema{type: :array, minItems: 1, maxItems: 20, items: Question.schema()},
        ui: Ui.input()
      },
      required: [:project_id, :key, :name, :questions],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.create",
    summary: "Create a survey",
    description: """
    Defines a survey for the project (a draft in every environment until surveys.set_state activates it). key is
    unique per project. questions: 1..20 of {id unique, type nps (0..10) | csat (1..5) | ces (1..7) | rating
    (1..scale, scale 2..10) | single_choice | multi_choice (choices 2..20 {value, label}) | open_text, prompt,
    required, low_label, high_label}; a rating or csat question may carry its own sentiment_options (the
    feedback_settings option schema), which win over the environment's options for that question. The first
    answered nps/csat/ces/rating question sets the response's rating. A custom:<name> type is a survey kit's custom
    input (settings checked against the kit's settings_schema; answers against its value_schema, copied in). ui:
    {template, kit}, UI Kit items (uik_ id or path) that render this survey instead of the environment's.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/projects/:project_id/surveys"},
    risk: :write,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "nps-q4",
          name: "NPS Q4",
          questions: Item.questions()
        },
        output: Item.example(),
        note: "an NPS survey with a follow-up question"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id
    attrs = input |> Ket.Op.params() |> Map.delete(:project_id)

    with {:ok, attrs} <- Kit.prepare(pid, attrs),
         {:ok, s} <- Surveys.create(pid, attrs),
         do: {:ok, Surveys.render(s), %{id: [nil, s.id], key: [nil, s.key]}}
  end
end
