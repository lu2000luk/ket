defmodule Ket.Ops.Flags.AdvanceRollout do
  @moduledoc "Op `flags.advance_rollout` (05 §5.1, §16)."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.{EnvFlag, RolloutPlan, SetState}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsAdvanceRolloutInput",
      type: :object,
      properties:
        Map.put(RolloutPlan.ref_properties(), :comment, %Schema{type: :string, maxLength: 500}),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.advance_rollout",
    summary: "Apply a rollout plan's next step now",
    description: """
    Applies the next step of an active or paused rollout plan now instead of waiting for it (a paused plan becomes
    active again); the step after it is timed from now. The last step completes the plan.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id/advance"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: RolloutPlan.example(),
        note: "skip the wait"
      }
    ]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with :ok <- SetState.script_gate(actor, input.key, opts[:target]),
         {:ok, old} <- Rollouts.get(env_id, RolloutPlan.ref(input)),
         {:ok, p} <- Rollouts.advance(env_id, RolloutPlan.ref(input), actor) do
      {:ok, RolloutPlan.render(p),
       %{
         status: [old.status, p.status],
         current_step: [old.current_step, p.current_step],
         comment: [nil, input.comment]
       }}
    end
  end
end
