defmodule Ket.Ops.Findings.SettingsUpdate do
  @moduledoc "Op `findings.settings_update` (07 §8.2, OD-69): turn anomaly detection or notifications on or off."

  alias Ket.Agent.Findings
  alias Ket.Ops.Digests.Reach
  alias Ket.Ops.Findings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        anomalies_enabled: %Schema{
          type: :boolean,
          nullable: true,
          description: "this env; null returns to the default (on for production)"
        },
        notify: %Schema{type: :boolean, description: "project-wide"},
        min_severity: %Schema{type: :string, enum: ~w(info warning critical)},
        channels: %Schema{
          type: :array,
          maxItems: 10,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "0..10 of discord {url|url_secret}, slack {url|url_secret} or {token_secret, channel}, email {to}, " <>
              "webhook {url|url_secret, secret?}, pagerduty {routing_key_secret}, msteams {url|url_secret}"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "findings.settings_update",
    summary: "Change anomaly detection settings",
    description: """
    Sets anomaly detection for the environment (anomalies_enabled; null returns to the default, on for production)
    and the project's finding notifications: notify (off by default, OD-69: findings only land in the inbox and the
    digest), min_severity and channels (the crash alert action shapes; *_secret fields name project secrets). When
    notify is on, each new finding at or above min_severity is sent once to every channel. Omitted keys are kept.
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/findings-settings"},
    # channels are egress targets (and may hold webhook URLs): a model never sets them
    risk: :egress,
    sensitive_inputs: [:channels],
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", notify: true, min_severity: "critical"},
        output: Settings.example(%{notify: true, min_severity: "critical"}),
        note: "send critical findings to the channels"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    patch =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id])
      |> Map.merge(Ket.Op.nulls(opts, [:anomalies_enabled]))

    env = Ket.Tenancy.get_environment(opts[:target].env_id)
    project = Ket.Tenancy.get_project(env.project_id)

    with :ok <- project_reach(actor, patch, opts[:target]),
         {:ok, {old, new}} <- Findings.update_settings(project, env, patch) do
      changes =
        for k <- Map.keys(patch), into: %{}, do: {k, [old[to_string(k)], new[to_string(k)]]}

      {:ok, Settings.view(new), %{findings_settings: changes}}
    end
  end

  # notify, min_severity and channels are project-wide
  defp project_reach(actor, patch, target) do
    if Enum.any?([:notify, :min_severity, :channels], &Map.has_key?(patch, &1)),
      do: Reach.check(actor, "insights:write", target),
      else: :ok
  end
end
