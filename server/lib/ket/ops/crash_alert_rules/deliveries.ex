defmodule Ket.Ops.CrashAlertRules.Deliveries do
  @moduledoc "Op `crash_alert_rules.deliveries` (06 §2.10): a rule's delivery history, one row per action and alert."

  alias Ket.Crashes.AlertRules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesDeliveriesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`alr_` id"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 100, description: "default 50"},
        after: %Schema{type: :string, description: "the previous page's `next`"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashAlertRulesDeliveriesOutput",
      type: :object,
      properties: %{
        deliveries: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "the delivery job's id"},
              action: %Schema{type: :integer, description: "index into the rule's actions"},
              event: %Schema{type: :string, enum: ~w(trigger resolve)},
              issue_id: %Schema{type: :string},
              short_id: %Schema{type: :string, nullable: true},
              title: %Schema{type: :string, nullable: true},
              state: %Schema{
                type: :string,
                enum: ~w(pending sending retrying sent failed cancelled),
                description:
                  "pending (queued or scheduled), sending, retrying (an attempt failed, another follows), sent, failed (attempts used up), cancelled (the rule or action is gone)"
              },
              attempt: %Schema{type: :integer},
              max_attempts: %Schema{type: :integer},
              error: %Schema{type: :string, nullable: true, description: "the last failure"},
              inserted_at: %Schema{type: :string, format: :"date-time"},
              finished_at: %Schema{type: :string, format: :"date-time", nullable: true}
            }
          }
        },
        next: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "crash_alert_rules.deliveries",
    summary: "List a crash alert rule's deliveries",
    description: """
    The delivery history of a crash alert rule, newest first: one row per action and alert (a Discord post, an
    email, a script run...) with its state (pending, sending, retrying, sent, failed, cancelled), attempts and the
    last error. Rows are kept as long as the job queue keeps finished jobs. Test sends are not listed.
    """,
    permission: "alerts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/crash-alert-rules/:id/deliveries"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "alr_01h455vb4pex5vsknk084sn02q"},
        output: %{
          deliveries: [
            %{
              id: "1042",
              action: 1,
              event: "trigger",
              issue_id: "iss_01h455vb4pex5vsknk084sn02q",
              short_id: "API-12",
              title: "TypeError: x is undefined",
              state: "retrying",
              attempt: 1,
              max_attempts: 5,
              error:
                "script crash-alert has no live jobs.run:crash-alert handler in this environment",
              inserted_at: "2026-11-30T10:00:00Z",
              finished_at: nil
            }
          ],
          next: nil
        },
        note: "a script action whose script is not deployed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, rule} <- AlertRules.fetch(target.env_id, input.id),
         {:ok, after_id} <- cursor(input.after) do
      {jobs, next} = AlertRules.deliveries(rule.id, input.limit || 50, after_id)
      {:ok, %{deliveries: Enum.map(jobs, &render/1), next: next && Integer.to_string(next)}}
    end
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> {:error, Ket.Error.new(:invalid_input, "after must be a previous page's next")}
    end
  end

  defp render(j) do
    a = j.args

    %{
      id: Integer.to_string(j.id),
      action: a["action"],
      event: a["event"] || "trigger",
      issue_id: a["issue_id"],
      short_id: a["short_id"],
      title: a["title"],
      state: state(j.state),
      attempt: j.attempt,
      max_attempts: j.max_attempts,
      error: error(List.last(j.errors || [])),
      inserted_at: j.inserted_at,
      finished_at: j.completed_at || j.discarded_at || j.cancelled_at
    }
  end

  defp state("completed"), do: "sent"
  defp state("discarded"), do: "failed"
  defp state("cancelled"), do: "cancelled"
  defp state("retryable"), do: "retrying"
  defp state("executing"), do: "sending"
  defp state(_queued), do: "pending"

  # Oban stores "** (Oban.PerformError) <worker> failed with {:error, \"why\"}": keep the why
  defp error(nil), do: nil

  defp error(%{"error" => e}) when is_binary(e) do
    case Regex.run(~r/(?:failed|cancelled) with (?:\{:(?:error|cancel), )?"(.*)"\}?\s*\z/s, e) do
      [_, why] -> String.replace(why, ~s(\\"), ~s("))
      _ -> e |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 500)
    end
  end

  defp error(_), do: nil
end
