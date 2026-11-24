defmodule Ket.Ops.CrashAlertRules.Get do
  @moduledoc "Op `crash_alert_rules.get` (06 §2.10): one crash alert rule."

  alias Ket.Crashes.AlertRules
  alias Ket.Ops.CrashAlertRules.RuleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesGetInput",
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
    name: "crash_alert_rules.get",
    summary: "Read a crash alert rule",
    description:
      "Reads one crash alert rule of the environment: conditions, filters, actions, interval and digest mode.",
    permission: "alerts:read",
    scope: :environment,
    input: Input,
    output: RuleView,
    http: {:get, "/api/v1/environments/:env_id/crash-alert-rules/:id"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "alr_01h455vb4pex5vsknk084sn02q"},
        output: RuleView.example(),
        note: "a rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- AlertRules.fetch(opts[:target].env_id, input.id),
         do: {:ok, RuleView.render(r)}
  end
end
