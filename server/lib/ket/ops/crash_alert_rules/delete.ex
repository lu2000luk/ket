defmodule Ket.Ops.CrashAlertRules.Delete do
  @moduledoc "Op `crash_alert_rules.delete` (06 §2.10): remove a crash alert rule."

  alias Ket.Crashes.AlertRules
  alias Ket.Ops.CrashAlertRules.RuleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesDeleteInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`alr_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.delete",
    summary: "Delete a crash alert rule",
    description: """
    Deletes a crash alert rule; its queued notifications are cancelled when they run. Returns the deleted rule.
    There is no undo, so agents need a human confirmation.
    """,
    permission: "alerts:write",
    scope: :environment,
    input: Input,
    output: RuleView,
    http: {:delete, "/api/v1/environments/:env_id/crash-alert-rules/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "alr_01h455vb4pex5vsknk084sn02q"},
        output: RuleView.example(),
        note: "delete a rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- AlertRules.delete(opts[:target].env_id, input.id) do
      {:ok, RuleView.render(r), %{rule: [r.id, nil]}}
    end
  end
end
