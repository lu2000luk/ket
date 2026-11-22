defmodule Ket.Ops.Flags.RolloutPlan do
  @moduledoc false
  # output schema of the rollout plan Ops (05 §5.1) and their shared input fields
  require OpenApiSpex
  alias Ket.Flags.Rollouts
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "FlagRolloutPlan",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`frp_` id"},
      flag_id: %Schema{type: :string},
      key: %Schema{type: :string, description: "flag key"},
      env_id: %Schema{type: :string},
      rule_id: %Schema{type: :string, description: "the rule whose rollout moves, or `$default`"},
      plan: %Schema{type: :object},
      guards: %Schema{type: :array, items: %Schema{type: :object}},
      status: %Schema{
        type: :string,
        enum: ["active", "paused", "halted", "completed", "cancelled"]
      },
      current_step: %Schema{type: :integer, description: "steps applied so far"},
      next_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when the next step is due (null unless active)"
      },
      stepped_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when the last step was applied (or the plan set)"
      },
      applied_rollout: %Schema{type: :integer, nullable: true},
      halt_reason: %Schema{
        type: :object,
        nullable: true,
        description:
          "why it stopped: `reason` manual | manual_override | rule_missing | kill_switch | error | cancelled | guard, `by`, `at`, `comment`/`message`; a guard halt adds `action` and `guards` (the breached guards' evidence)"
      },
      started_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when the plan was set: the guards compare exposures since then"
      },
      guards_checked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      guard_results: %Schema{
        type: :array,
        nullable: true,
        items: %Schema{type: :object},
        description:
          "the last guard check, per guard: `metric`, `breached`, `reason`, `treatment`/`control` `{n, mean}`, `checks` [{test, threshold, lift, bound | value, breached}], `error`"
      },
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"},
      schedule: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            step: %Schema{type: :integer},
            rollout: %Schema{type: :integer},
            applied: %Schema{type: :boolean},
            due_at: %Schema{type: :string, format: :"date-time", nullable: true}
          }
        }
      }
    }
  })

  @fields [
    :id,
    :flag_id,
    :key,
    :env_id,
    :rule_id,
    :plan,
    :guards,
    :status,
    :current_step,
    :next_at,
    :stepped_at,
    :applied_rollout,
    :halt_reason,
    :created_by,
    :started_at,
    :guards_checked_at,
    :guard_results
  ]

  @doc false
  def render(p),
    do:
      p
      |> Map.take(@fields)
      |> Map.merge(%{
        created_at: p.inserted_at,
        updated_at: p.updated_at,
        schedule: Rollouts.schedule(p)
      })

  @doc false
  # env_id + key + rule_id: a plan's address
  def ref_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      key: %Schema{type: :string, description: "Flag key"},
      rule_id: %Schema{
        type: :string,
        description: "the rule id (`r1`, ...) whose rollout the plan moves, or `$default`"
      }
    }

  @doc false
  def ref(input), do: %{key: input.key, rule_id: input.rule_id}

  @doc false
  def example do
    %{
      id: "frp_01h455vb4pex5vsknk084sn02q",
      flag_id: "flg_01h455vb4pex5vsknk084sn02q",
      key: "new-checkout",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      rule_id: "r2",
      plan: %{
        mode: "linear",
        from: 1000,
        to: 100_000,
        step: 10_000,
        every_ms: 86_400_000
      },
      guards: [],
      status: "active",
      current_step: 1,
      next_at: "2026-03-02T10:00:00.000000Z",
      stepped_at: "2026-03-01T10:00:00.000000Z",
      applied_rollout: 1000,
      halt_reason: nil,
      created_by: "mem_01h455vb4pex5vsknk084sn02q",
      started_at: "2026-03-01T10:00:00.000000Z",
      guards_checked_at: nil,
      guard_results: nil,
      created_at: "2026-03-01T10:00:00.000000Z",
      updated_at: "2026-03-01T10:00:00.000000Z",
      schedule: [
        %{step: 0, rollout: 1000, applied: true, due_at: nil},
        %{step: 1, rollout: 11_000, applied: false, due_at: "2026-03-02T10:00:00.000000Z"}
      ]
    }
  end
end
