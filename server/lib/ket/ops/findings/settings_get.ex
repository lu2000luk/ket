defmodule Ket.Ops.Findings.SettingsGet do
  @moduledoc "Op `findings.settings_get` (07 §8.2, OD-69): anomaly detection and finding notification settings."

  alias Ket.Agent.Findings
  alias Ket.Ops.Findings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "findings.settings_get",
    summary: "Get anomaly detection settings",
    description: """
    Returns whether anomaly detection runs in the environment (default on for production, off elsewhere, OD-69)
    and the project's finding notification settings: notify (default false: findings stay in the inbox and the
    digest), min_severity (default warning) and the channels (alert actions, secrets by name).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/findings-settings"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(),
        note: "a production env with the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    env = Ket.Tenancy.get_environment(opts[:target].env_id)
    {:ok, Settings.view(Findings.settings(Ket.Tenancy.get_project(env.project_id), env))}
  end
end
