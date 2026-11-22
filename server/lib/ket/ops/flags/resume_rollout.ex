defmodule Ket.Ops.Flags.ResumeRollout do
  @moduledoc "Op `flags.resume_rollout` (05 §5.1, §16)."

  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.{EnvFlag, RolloutPlan, SetState}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsResumeRolloutInput",
      type: :object,
      properties:
        Map.put(RolloutPlan.ref_properties(), :comment, %Schema{type: :string, maxLength: 500}),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.resume_rollout",
    summary: "Resume a rollout plan",
    description: """
    Resumes a paused or halted rollout plan: its next step is due when the plan's timing says (counted from the
    last step applied), but not before now, and inside business_hours if the plan has them. Check the rule's
    current rollout first: the next step overwrites a manual change.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id/resume"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: RolloutPlan.example(),
        note: "continue from the current step"
      }
    ]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with :ok <- SetState.script_gate(actor, input.key, opts[:target]),
         {:ok, old} <- Rollouts.get(env_id, RolloutPlan.ref(input)),
         {:ok, p} <- Rollouts.resume(env_id, RolloutPlan.ref(input), actor) do
      {:ok, RolloutPlan.render(p),
       %{
         status: [old.status, p.status],
         current_step: [old.current_step, p.current_step],
         comment: [nil, input.comment]
       }}
    end
  end
end
