defmodule Ket.Ops.Flags.GetRolloutPlan do
  @moduledoc "Op `flags.get_rollout_plan` (05 §5.1): one rule's rollout plan with its schedule."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.RolloutPlan

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsGetRolloutPlanInput",
      type: :object,
      properties: RolloutPlan.ref_properties(),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.get_rollout_plan",
    summary: "Get a rule's rollout plan",
    description: """
    Returns the rollout plan of one rule (rule_id, or $default) of a flag in an environment: the plan, status
    (active, paused, halted, completed, cancelled), steps applied (current_step), when the next step is due
    (next_at), why it stopped (halt_reason) and the schedule of every step with its expected time.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:get, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: RolloutPlan.example(),
        note: "a linear plan after its first step"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Rollouts.get(opts[:target].env_id, RolloutPlan.ref(input)),
         do: {:ok, RolloutPlan.render(p)}
  end
end
