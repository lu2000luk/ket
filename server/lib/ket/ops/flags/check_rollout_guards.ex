defmodule Ket.Ops.Flags.CheckRolloutGuards do
  @moduledoc "Op `flags.check_rollout_guards` (05 §5.2): run a guarded rollout's checks now."

  alias Ket.Experiments.Guards
  alias Ket.Flags.Rollouts
  alias Ket.Ops.Flags.RolloutPlan
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCheckRolloutGuardsInput",
      type: :object,
      properties:
        Map.put(RolloutPlan.ref_properties(), :dry_run, %Schema{
          type: :boolean,
          description: "report only: nothing is stored and a breach does not halt the plan"
        }),
      required: [:env_id, :key, :rule_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCheckRolloutGuardsOutput",
      type: :object,
      properties: %{
        plan: RolloutPlan,
        results: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "per guard, as the plan's guard_results"
        },
        halted: %Schema{
          type: :string,
          nullable: true,
          enum: ["pause", "rollback"],
          description: "the halt action taken, null when no guard was breached"
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.check_rollout_guards",
    summary: "Check a guarded rollout now",
    description: """
    Runs the guards of an active rollout plan now instead of waiting for the 5-minute check: per guard the
    treatment (units in the rule's rollout) is compared with the control (units that matched the rule but fell
    out of its rollout) by the sequential test of the experiments engine, plus the absolute cap. A breached guard
    halts the plan (pause, or rollback to 0 %) unless dry_run. Returns the plan, each guard's evidence (units,
    rates, lift, confidence bound) and the action taken.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/rollout-plans/:rule_id/check"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    dry_run: true,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", rule_id: "r2"},
        output: %{
          plan: RolloutPlan.example(),
          results: [
            %{
              metric: "$crash_rate",
              action: "rollback",
              breached: false,
              reason: nil,
              treatment: %{n: 800, mean: 0.011},
              control: %{n: 7200, mean: 0.012},
              checks: [
                %{
                  test: "relative_increase",
                  threshold: 0.1,
                  lift: -0.08,
                  bound: -0.41,
                  breached: false
                }
              ]
            }
          ],
          halted: nil
        },
        note: "healthy"
      }
    ]

  # the ClickHouse queries run before the write transaction; `run/3` only stores and halts
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, p} <- Rollouts.get(opts[:target].env_id, RolloutPlan.ref(input)),
         :ok <- active(p),
         {:ok, r} <- Guards.check(p, halt: false),
         do: {:ok, Keyword.put(opts, :guard_results, r.results)}
  end

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, p} <- Rollouts.get(env_id, RolloutPlan.ref(input)),
         :ok <- active(p),
         {:ok, r} <-
           Guards.check(p, halt: input.dry_run != true, results: opts[:guard_results]) do
      out = %{plan: RolloutPlan.render(r.plan), results: r.results, halted: r.halted}
      {:ok, out, %{key: [nil, input.key], rule_id: [nil, input.rule_id], halted: [nil, r.halted]}}
    end
  end

  defp active(%{status: :active, guards: [_ | _]}), do: :ok

  defp active(p),
    do:
      {:error,
       Ket.Error.new(
         :conflict,
         "only an active plan with guards is checked (this one is #{p.status})"
       )}
end
