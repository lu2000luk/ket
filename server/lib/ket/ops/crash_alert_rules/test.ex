defmodule Ket.Ops.CrashAlertRules.Test do
  @moduledoc "Op `crash_alert_rules.test` (06 §2.13): send a sample notification through a rule's actions."

  alias Ket.Crashes.{AlertRules, Alerts}
  alias Ket.Ops.Issues.IssueView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`alr_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesTestOutput",
      type: :object,
      properties: %{
        results: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              action: %Schema{type: :integer, description: "index into the rule's actions"},
              type: %Schema{type: :string},
              ok: %Schema{type: :boolean},
              error: %Schema{
                type: :string,
                nullable: true,
                description: "why the channel refused it"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.test",
    summary: "Send a test notification through a crash alert rule",
    description: """
    Sends a sample alert (Test alert from Ket) through every action of the rule now, ignoring its conditions,
    interval and digest mode, and reports per action whether the channel accepted it (HTTP 2xx, SMTP 250) or why
    not; a script action runs its handler with a sample alert. Use it after adding or changing an action.
    """,
    permission: "alerts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/crash-alert-rules/:id/test"},
    risk: :egress,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "alr_01h455vb4pex5vsknk084sn02q"},
        output: %{results: [%{action: 0, type: "discord", ok: true, error: nil}]},
        note: "the Discord webhook accepted the sample"
      }
    ]

  # outside the write transaction: the sends and the script run must not hold the DB (a script job reads it from
  # another process)
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, out} <- send_test(input, opts[:target]), do: {:ok, Keyword.put(opts, :out, out)}
  end

  @impl true
  def run(_actor, input, opts) do
    case opts[:out] do
      nil -> send_test(input, opts[:target])
      out -> {:ok, out}
    end
  end

  defp send_test(input, target) do
    with {:ok, r} <- AlertRules.fetch(target.env_id, input.id) do
      {:ok, %{results: Alerts.test(target, r, IssueView.slug(target))}}
    end
  end
end
