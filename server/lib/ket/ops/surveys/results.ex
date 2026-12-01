defmodule Ket.Ops.Surveys.Results do
  @moduledoc "Op `surveys.results` (06 §3.5, §7): a survey's responses, NPS, CSAT and CES in an environment."

  alias Ket.Feedback.Surveys
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysResultsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        survey_id: %Schema{type: :string, description: "`srv_` id or key"},
        since: %Schema{type: :string, format: :"date-time"},
        until: %Schema{type: :string, format: :"date-time"},
        include_test: %Schema{
          type: :boolean,
          description: "count test responses (surveys.submit_test) too; default false"
        }
      },
      required: [:env_id, :survey_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysResultsOutput",
      type: :object,
      properties: %{
        survey_id: %Schema{type: :string},
        responses: %Schema{type: :integer},
        test_responses: %Schema{
          type: :integer,
          description: "test responses in the window (left out of the rest unless include_test)"
        },
        questions: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            additionalProperties: true,
            description:
              "id, type, answered, distribution {answer: count}; nps: promoters, passives, detractors, nps " <>
                "(-100..100); csat: csat (% of 4-5), average; ces and rating: average"
          }
        },
        sentiment: %Schema{
          type: :object,
          properties: %{
            average_score: %Schema{type: :number, nullable: true},
            counts: %Schema{type: :object, additionalProperties: %Schema{type: :integer}}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "surveys.results",
    summary: "Survey results and NPS",
    description: """
    Aggregates a survey's responses in the environment (optionally since / until): the response count; per
    question the answer distribution and, by type, NPS (promoters 9-10, passives 7-8, detractors 0-6, nps = %
    promoters - % detractors, -100..100), CSAT (% of answers 4-5 and the average), the average CES or rating, and
    choice counts; plus the stored sentiment (average score 0..1 and counts per option value, removed options
    included). Responses are feedback rows with source survey (feedback.list survey_id lists them); the
    $survey_response event carries the same answers for insights such as an NPS trend. Test responses are only
    counted in test_responses unless include_test.
    """,
    permission: "surveys:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/surveys/:survey_id/results"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", survey_id: "nps-q4"},
        output: %{
          survey_id: "srv_01h455vb4pex5vsknk084sn02q",
          responses: 4,
          test_responses: 1,
          questions: [
            %{
              id: "nps",
              type: "nps",
              answered: 4,
              distribution: %{"10" => 2, "8" => 1, "3" => 1},
              promoters: 2,
              passives: 1,
              detractors: 1,
              nps: 25.0
            },
            %{id: "why", type: "open_text", answered: 3}
          ],
          sentiment: %{average_score: nil, counts: %{}}
        },
        note: "NPS 25"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, s} <- Surveys.get(target.project_id, input.survey_id),
         do:
           {:ok,
            Surveys.results(
              target.env_id,
              s,
              Map.take(Ket.Op.params(input), [:since, :until, :include_test])
            )}
  end
end
