defmodule Ket.Ops.CrashAlertRules.Update do
  @moduledoc "Op `crash_alert_rules.update` (06 §2.10): change a crash alert rule."

  alias Ket.Crashes.AlertRules
  alias Ket.Ops.CrashAlertRules.RuleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesUpdateInput",
      type: :object,
      properties:
        Map.merge(RuleView.input_fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`alr_` id"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.update",
    summary: "Change a crash alert rule",
    description: """
    Changes the given fields of a crash alert rule (lists are replaced whole; digest: null turns digest mode off);
    the result is validated like a new rule. enabled: false pauses it. Edge nodes apply the change within seconds.
    """,
    permission: "alerts:write",
    scope: :environment,
    input: Input,
    output: RuleView,
    http: {:patch, "/api/v1/environments/:env_id/crash-alert-rules/:id"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "alr_01h455vb4pex5vsknk084sn02q",
          enabled: true
        },
        output: RuleView.example(),
        note: "resume a paused rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:digest]))
      |> Map.drop([:env_id, :id])

    with {:ok, r, changes} <- AlertRules.update(opts[:target], input.id, params) do
      {:ok, RuleView.render(r), Map.new(changes, fn {k, v} -> {k, [nil, v]} end)}
    end
  end
end
