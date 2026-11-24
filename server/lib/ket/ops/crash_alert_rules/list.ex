defmodule Ket.Ops.CrashAlertRules.List do
  @moduledoc "Op `crash_alert_rules.list` (06 §2.10): an environment's crash alert rules."

  alias Ket.Crashes.AlertRules
  alias Ket.Ops.CrashAlertRules.RuleView
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesListOutput",
      type: :object,
      properties: %{rules: %Schema{type: :array, items: RuleView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.list",
    summary: "List crash alert rules",
    description: """
    Lists the environment's crash alert rules oldest first, paged with limit/after: conditions (new issue,
    regression, frequency, unique users, priority at least, escalating), occurrence filters, the channel actions
    (Discord, Slack, email, webhook, PagerDuty, Teams), the per-issue action interval and digest mode.
    """,
    permission: "alerts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/crash-alert-rules"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{rules: [RuleView.example()], next: nil},
        note: "one rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- AlertRules.list(opts[:target].env_id, Page.opts(input)) do
      {:ok, %{rules: Enum.map(rows, &RuleView.render/1), next: next}}
    end
  end
end
