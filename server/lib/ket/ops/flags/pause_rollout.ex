defmodule Ket.Ops.Flags.PauseRollout do
  @moduledoc "Op `flags.pause_rollout` (05 §5.1, §16)."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.RolloutPlan
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsPauseRolloutInput",
      type: :object,
      properties:
        Map.put(RolloutPlan.ref_properties(), :comment, %Schema{type: :string, maxLength: 500}),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.pause_rollout",
    summary: "Pause a rollout plan",
    description: """
    Pauses an active rollout plan: no further step is applied and the rule's rollout stays where it is. Resume it
    with flags.resume_rollout. A manual change of the rule's rollout, removing the rule or the kill switch pauses a
    plan by itself (halt_reason says why).
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id/pause"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: RolloutPlan.example(),
        note: "stop advancing"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with :ok <- Ket.Ops.Flags.SetState.script_gate(actor, input.key, opts[:target]),
         {:ok, old} <- Rollouts.get(env_id, RolloutPlan.ref(input)),
         {:ok, p} <- Rollouts.pause(env_id, RolloutPlan.ref(input), actor, input.comment) do
      {:ok, RolloutPlan.render(p),
       %{
         status: [old.status, p.status],
         current_step: [old.current_step, p.current_step],
         comment: [nil, input.comment]
       }}
    end
  end
end
