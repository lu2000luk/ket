defmodule Ket.Ops.CrashAlertRules.Create do
  @moduledoc "Op `crash_alert_rules.create` (06 §2.10): add a crash alert rule."

  alias Ket.Crashes.AlertRules
  alias Ket.Ops.CrashAlertRules.RuleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesCreateInput",
      type: :object,
      properties:
        Map.merge(RuleView.input_fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id, :name, :conditions, :actions],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.create",
    summary: "Create a crash alert rule",
    description: """
    Adds a crash alert rule to the environment (at most 200). It fires when its occurrence filters all hold and any
    (or all, match: all) of its conditions hold: new_issue, regression, frequency {count, window_s}, users {count,
    window_s}, priority_at_least {priority} (after crash.report hooks set it), issue_escalating. Each action
    (Discord, Slack, email, signed webhook, PagerDuty, Teams, an integration by name; URLs and keys can name
    project secrets) sends at most once per issue per action_interval_s (default 30 min). digest: hour, day or week
    turns the email actions into a digest of new issues. A crash.report script can call ctx.skipAlerts() to replace these alerts.
    """,
    permission: "alerts:write",
    scope: :environment,
    input: Input,
    output: RuleView,
    http: {:post, "/api/v1/environments/:env_id/crash-alert-rules"},
    risk: :write,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "Server crashes",
          conditions: [
            %{"type" => "new_issue"},
            %{"type" => "priority_at_least", "priority" => 5}
          ],
          filters: [%{"type" => "client", "in" => ["server"]}],
          actions: [
            %{"type" => "discord", "url_secret" => "alertsWebhook", "mention" => "everyone"}
          ]
        },
        output: RuleView.example(),
        note: "page Discord for new or urgent server crashes"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, r} <- AlertRules.create(opts[:target], params, RuleView.created_by(actor)) do
      {:ok, RuleView.render(r), %{rule: [nil, r.id]}}
    end
  end
end
