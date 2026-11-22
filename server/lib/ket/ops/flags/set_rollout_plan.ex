defmodule Ket.Ops.Flags.SetRolloutPlan do
  @moduledoc "Op `flags.set_rollout_plan` (05 §5.1, §16): an incremental rollout of one rule."

  alias Ket.Flags.{Rollouts, Store}
  alias Ket.Ops.Flags.{EnvFlag, RolloutPlan, SetState}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsSetRolloutPlanInput",
      type: :object,
      properties:
        Map.merge(RolloutPlan.ref_properties(), %{
          plan: %Schema{
            type: :object,
            description:
              "`{mode: steps, steps: [{at | after_ms, rollout}], business_hours?, split?}` or `{mode: linear, from, to, step, every_ms, start_at?, business_hours?, split?}`"
          },
          guards: %Schema{
            type: :array,
            maxItems: 10,
            items: %Schema{type: :object},
            description:
              "`{metric, action: pause | rollback, max_relative_increase | max_relative_decrease | max_absolute, min_units?, event?}`"
          },
          dry_run: %Schema{
            type: :boolean,
            description: "validate and return the plan with its schedule; nothing is stored"
          }
        }),
      required: [:env_id, :key, :rule_id, :plan],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.set_rollout_plan",
    summary: "Roll a flag rule out in steps",
    description: """
    Sets the incremental rollout plan of one rule (rule_id, or $default for default_serve) of a flag in an
    environment, replacing any plan of that rule. Rollouts are integers 0..100000 (1 = 0.001 %). mode steps:
    steps [{at (ISO time) | after_ms (after the previous step), rollout}]; mode linear: from, to, step, every_ms
    (>= 60000), start_at? (e.g. +10 % a day). Optional business_hours {tz, days (ISO 1..7), from, to "HH:MM"}: steps
    only advance inside them. Optional split [[variant, weight]] for the rule; else it keeps its split (a serve rule
    becomes [[variant, 100000]]). A first step due now is applied at once; a step job checks every minute. A manual
    change of that rule's rollout, removing the rule or the kill switch pauses the plan. guards are stored for
    guarded rollouts. dry_run returns the schedule without storing.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: RolloutPlan,
    http: {:put, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    dry_run: true,
    undo: {:inverse, "flags.cancel_rollout"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          rule_id: "r2",
          plan: %{mode: "linear", from: 1000, to: 100_000, step: 10_000, every_ms: 86_400_000}
        },
        output: RolloutPlan.example(),
        note: "1 % now, then +10 % a day"
      }
    ]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    attrs = %{rule_id: input.rule_id, plan: input.plan, guards: input.guards}
    set = fn -> Rollouts.set(env_id, input.key, attrs, actor) end

    with :ok <- SetState.script_gate(actor, input.key, opts[:target]) do
      if input.dry_run, do: dry_run(set), else: render(set.())
    end
  end

  defp render({:ok, plan}), do: {:ok, RolloutPlan.render(plan)}
  defp render(error), do: error

  # the plan as setting it would leave it, in a rolled-back transaction
  defp dry_run(set) do
    with {:ok, plan, _} <- Store.preview(set, fn -> nil end),
         do: {:ok, RolloutPlan.render(plan), %{dry_run: [nil, true]}}
  end
end
