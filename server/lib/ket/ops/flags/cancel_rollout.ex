defmodule Ket.Ops.Flags.CancelRollout do
  @moduledoc "Op `flags.cancel_rollout` (05 §5.1, §16)."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.RolloutPlan
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCancelRolloutInput",
      type: :object,
      properties:
        Map.put(RolloutPlan.ref_properties(), :comment, %Schema{type: :string, maxLength: 500}),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.cancel_rollout",
    summary: "Cancel a rollout plan",
    description: """
    Cancels a rollout plan that has not finished: no further step is applied and the rule keeps its current rollout
    (to roll back, set the rollout with flags.update or turn the flag off with flags.toggle). A cancelled plan stays
    readable; setting a new plan for the rule replaces it.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id/cancel"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: RolloutPlan.example(),
        note: "stop for good"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with :ok <- Ket.Ops.Flags.SetState.script_gate(actor, input.key, opts[:target]),
         {:ok, old} <- Rollouts.get(env_id, RolloutPlan.ref(input)),
         {:ok, p} <- Rollouts.cancel(env_id, RolloutPlan.ref(input), actor, input.comment) do
      {:ok, RolloutPlan.render(p),
       %{
         status: [old.status, p.status],
         current_step: [old.current_step, p.current_step],
         comment: [nil, input.comment]
       }}
    end
  end
end
