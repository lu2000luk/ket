defmodule Ket.Ops.Compliance.ReapplyErasures do
  @moduledoc """
  Op `compliance.reapply_erasures` (06 §5.6.3 Backups, §7): after a restore, re-runs every erasure filed since
  the backup. Also `mix ket.compliance.reapply_erasures --since <iso8601>`.
  """

  alias Ket.Compliance.DSR
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceReapplyErasuresInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        since: %Schema{
          type: :string,
          format: :"date-time",
          description: "the backup's time: erasures requested after it run again"
        }
      },
      required: [:env_id, :since],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceReapplyErasuresOutput",
      type: :object,
      properties: %{
        requests: %Schema{type: :integer, description: "erase requests started again"}
      }
    })
  end

  use Ket.Op,
    name: "compliance.reapply_erasures",
    summary: "Re-run erasures after a backup restore",
    description: """
    After restoring the environment's data from a backup, re-runs every erase request filed after the backup's
    time (since): each is resolved again and erased from every store, as when it was first processed. Backups
    cannot be edited, so this is a mandatory step of every restore. Returns how many requests were started again;
    follow them with dsr.list.
    """,
    permission: "dsr:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/compliance/reapply-erasures"},
    risk: :destructive,
    confirm: :always,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", since: "2026-11-01T00:00:00Z"},
        output: %{requests: 12},
        note: "after restoring the 1 November backup"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    {:ok, n} = DSR.reapply(input.since, opts[:target].env_id)
    {:ok, %{requests: n}, %{since: [nil, input.since], requests: [nil, n]}}
  end
end
