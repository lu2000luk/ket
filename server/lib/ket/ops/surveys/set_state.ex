defmodule Ket.Ops.Surveys.SetState do
  @moduledoc "Op `surveys.set_state` (06 §3.5, §7): run, pause or target a survey in one environment."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.State
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SurveysSetStateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        survey_id: %Schema{type: :string, description: "`srv_` id or key"},
        status: %Schema{type: :string, enum: ~w(draft active paused completed)},
        targeting: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            when: %Schema{type: :string, maxLength: 4096, nullable: true},
            percentage: %Schema{type: :number, minimum: 0, maximum: 100}
          },
          additionalProperties: false
        },
        starts_at: %Schema{type: :string, format: :"date-time", nullable: true},
        ends_at: %Schema{type: :string, format: :"date-time", nullable: true}
      },
      required: [:env_id, :survey_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "surveys.set_state",
    summary: "Run or target a survey in an environment",
    description: """
    Sets a survey's state in one environment: status (draft, active, paused, completed; only active surveys are
    served, active or paused ones accept responses), targeting {when: a KEX boolean over the flag context, e.g.
    user.props.plan == "pro" or inCohort("power_users"), percentage 0..100 of users hashed on their id} (null
    clears it: everyone), and an optional starts_at / ends_at window. Omitted fields are kept. Served through
    /f/v1/evaluate include surveys: at most one survey per user per survey_cooldown_days (default 14), never one the
    user already answered.
    """,
    permission: "surveys:write",
    scope: :environment,
    input: Input,
    output: State,
    http: {:put, "/api/v1/environments/:env_id/surveys/:survey_id/state"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          survey_id: "nps-q4",
          status: "active",
          targeting: %{when: ~s(user.props.plan == "pro"), percentage: 20}
        },
        output: State.example(),
        note: "show the NPS survey to 20 % of pro users"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :survey_id])
      |> Map.merge(Ket.Op.nulls(opts, [:targeting, :starts_at, :ends_at]))

    with {:ok, s} <- Surveys.get(target.project_id, input.survey_id),
         {:ok, {old, new}} <- Surveys.set_state(target.env_id, s, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(new, k)]} end)
      {:ok, Surveys.render_state(new), changes}
    end
  end
end
