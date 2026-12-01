defmodule Ket.Ops.Surveys.SubmitTest do
  @moduledoc "Op `surveys.submit_test` (06 §3.5): a test response, what the dashboard's \"Take test survey\" sends."

  alias Ket.Feedback.{Inbox, Ingest, Surveys}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysSubmitTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        survey_id: %Schema{type: :string, description: "`srv_` id or key"},
        answers: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            ~s({question_id: answer}, as an SDK sends them; "<id>.other" holds an Other choice's text)
        }
      },
      required: [:env_id, :survey_id, :answers],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysSubmitTestOutput",
      type: :object,
      properties: %{
        feedback_id: %Schema{type: :string, description: "the stored response (`fbk_`)"},
        survey_id: %Schema{type: :string},
        answers: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the answers as stored (questions off the logic path dropped)"
        }
      }
    })
  end

  use Ket.Op,
    name: "surveys.submit_test",
    summary: "Send a test response to a survey",
    description: """
    Stores one response to a survey in the environment, flagged as a test (metadata.test), with the same checks as
    an SDK response: answers validated per question type, logic followed (questions off the path are not required
    and their answers dropped), required questions enforced. The survey may be in any state, draft included. A test
    response has no user, is left out of surveys.results unless include_test (it is counted in test_responses),
    never marks anyone answered and emits no $survey_response; it is a feedback row with source survey.
    """,
    permission: "surveys:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/surveys/:survey_id/test_responses"},
    risk: :write,
    toolset: :feedback,
    sensitive_inputs: [:answers],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          survey_id: "nps-q4",
          answers: %{"nps" => 9, "why" => "Fast checkout"}
        },
        output: %{
          feedback_id: "fbk_01h455vb4pex5vsknk084sn02q",
          survey_id: "srv_01h455vb4pex5vsknk084sn02q",
          answers: %{"nps" => 9, "why" => "Fast checkout"}
        },
        note: "a test run of the NPS survey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]
    answers = Map.new(input.answers, fn {k, v} -> {to_string(k), v} end)

    with {:ok, s} <- Surveys.get(target.project_id, input.survey_id),
         {:ok, %{id: id}} <-
           Ingest.create(target.env_id, %{
             source: "survey",
             test: true,
             metadata: %{"survey_id" => s.id, "answers" => answers}
           }),
         {:ok, e} <- Inbox.get(target.env_id, id) do
      answers = e.metadata["answers"]
      {:ok, %{feedback_id: id, survey_id: s.id, answers: answers}, %{feedback_id: [nil, id]}}
    end
  end
end
