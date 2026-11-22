defmodule Ket.Ops.Surveys.Evaluate do
  @moduledoc "Op `surveys.evaluate` (06 §3.5): which survey a user would be shown now (a dry run)."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.{Item, Wire}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysEvaluateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        context: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            ~s(the flag evaluation context, e.g. {"user": {"appId": "u_1", "props": {"plan": "pro"}}})
        }
      },
      required: [:env_id, :context],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysEvaluateOutput",
      type: :object,
      properties: %{surveys: %Schema{type: :array, items: Wire}}
    })
  end

  use Ket.Op,
    name: "surveys.evaluate",
    summary: "Preview which survey a user gets",
    description: """
    Evaluates the environment's active surveys for a flag context, as POST /f/v1/evaluate with include surveys does
    for SDKs, without recording anything: the user's cooldown (survey_cooldown_days since $survey_last_shown), the
    surveys they answered, each survey's window, percentage and targeting when are applied, and at most one survey
    is returned in the SDK form (questions with their effective sentiment_options, the widget feedback_config).
    The context is trusted (profile props, cohorts and User Store are filled for user.appId).
    """,
    permission: "surveys:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/surveys/evaluate"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          context: %{"user" => %{"appId" => "u_1", "props" => %{"plan" => "pro"}}}
        },
        output: %{
          surveys: [
            %{
              id: "srv_01h455vb4pex5vsknk084sn02q",
              key: "nps-q4",
              name: "NPS Q4",
              description: nil,
              questions: Item.questions(),
              feedback_config: %{"version" => "kq3ZcB0bLw8e1m2X"}
            }
          ]
        },
        note: "a pro user gets the NPS survey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    {surveys, _} =
      Surveys.for_request(opts[:target].env_id, stringify(input.context),
        trusted: true,
        mark: false
      )

    {:ok, %{surveys: surveys}}
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v
end
