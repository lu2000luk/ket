defmodule Ket.Ops.RetentionPolicies.Update do
  @moduledoc "Op `retention_policies.update` (06 §5.5, §7): always needs a human approval for agents."

  alias Ket.Compliance.Retention
  alias Ket.Compliance.Retention.Stores
  alias Ket.Ops.RetentionPolicies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RetentionPoliciesUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        data_kind: %Schema{type: :string, enum: Retention.names()},
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 3650,
          nullable: true,
          description:
            "days to keep, within the kind's range; null resets the kind to its default"
        }
      },
      required: [:env_id, :data_kind, :days],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RetentionPoliciesUpdateOutput",
      type: :object,
      properties: %{
        policy: Policy,
        existing_data: %Schema{
          type: :string,
          enum: ["deleted_at_next_window", "keeps_old_expiry", "unchanged", "not_enforced"],
          description:
            "shorter: existing data past the new retention is deleted at the next daily window (02:30 UTC); " <>
              "longer: existing data keeps its old expiry; not_enforced: no job deletes this kind yet"
        }
      }
    })
  end

  use Ket.Op,
    name: "retention_policies.update",
    summary: "Change how long an environment keeps a data kind",
    description: """
    Sets the retention in days of one data kind of the environment (within the kind's min and max; see
    retention_policies.list), or resets it to the default with days null. New data gets the new retention. A
    shorter retention deletes existing data past it at the next daily window (02:30 UTC); a longer one applies to
    new data only, existing data keeps its old expiry. For user_kv and computed, days without a write after which
    a user's User Store keys or computed values are removed. Enforced today: events, crash_occurrences, feedback
    (ClickHouse mirror), ai_requests, flag_exposures, script_invocations, audit_entries, user_kv, computed,
    dsr_records; other kinds are stored and answer existing_data not_enforced.
    """,
    permission: "compliance:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/retention-policies/:data_kind"},
    risk: :write,
    confirm: :always,
    toolset: :compliance,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          data_kind: "crash_occurrences",
          days: 30
        },
        output: %{
          policy: Policy.example(%{days: 30, custom: true, updated_at: "2026-11-22T10:00:00Z"}),
          existing_data: "deleted_at_next_window"
        },
        note: "keep crashes 30 days"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, policy, {old, new}} <-
           Retention.put(opts[:target].env, input.data_kind, input.days) do
      existing =
        if Stores.enforced?(input.data_kind), do: existing(old, new), else: "not_enforced"

      {:ok, %{policy: policy, existing_data: existing},
       %{data_kind: input.data_kind, days: [old, new]}}
    end
  end

  defp existing(same, same), do: "unchanged"

  defp existing(old, new),
    do: if(Retention.shorter?(old, new), do: "deleted_at_next_window", else: "keeps_old_expiry")
end
