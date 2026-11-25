defmodule Ket.Ops.Digests.SettingsGet do
  @moduledoc "Op `digests.settings_get` (07 §8.3): digest schedule and delivery channels."

  alias Ket.Agent.Digests
  alias Ket.Ops.Digests.{Reach, Settings}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsSettingsGetInput",
      type: :object,
      properties: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "digests.settings_get",
    summary: "Get digest settings",
    description: """
    Returns the project's digest settings: enabled (the weekly digest, Monday 08:00 project time; default true) and
    the delivery channels (none by default: digests are in-app only until a member adds email, webhook or chat
    channels, OD-69).
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/projects/:project_id/digest-settings"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{enabled: true, channels: []},
        note: "the defaults"
      }
    ]

  @impl true
  def run(actor, _input, opts) do
    with :ok <- Reach.check(actor, "insights:read", opts[:target]),
         do:
           {:ok,
            Settings.view(Digests.settings(Ket.Tenancy.get_project(opts[:target].project_id)))}
  end
end

defmodule Ket.Ops.Digests.SettingsUpdate do
  @moduledoc "Op `digests.settings_update` (07 §8.3, OD-69): turn digests or their channels on or off."

  alias Ket.Agent.Digests
  alias Ket.Ops.Digests.{Reach, Settings}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DigestsSettingsUpdateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        enabled: %Schema{type: :boolean},
        channels: %Schema{
          type: :array,
          maxItems: 10,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "0..10 of email {to}, webhook {url|url_secret, secret?} (Slack-compatible JSON: text), slack " <>
              "{url|url_secret} or {token_secret, channel}, discord {url|url_secret}, msteams {url|url_secret}"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "digests.settings_update",
    summary: "Change digest settings",
    description: """
    Sets the project's digest settings: enabled (the weekly Monday digest) and channels. Digests are in-app for
    every member; channels send each weekly digest by email (needs KET_SMTP_URL), a webhook (Slack-compatible
    JSON with text, plus digest_id and the period) or Slack, Discord, Teams. *_secret fields name project secrets.
    Omitted keys are kept; channels replaces the whole list.
    """,
    permission: "insights:write",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/projects/:project_id/digest-settings"},
    # channels are egress targets (and may hold webhook URLs): a model never sets them
    risk: :egress,
    sensitive_inputs: [:channels],
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          channels: [%{"type" => "email", "to" => ["team@example.com"]}]
        },
        output: %{enabled: true, channels: [%{"type" => "email", "to" => ["team@example.com"]}]},
        note: "email the weekly digest"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    patch = input |> Ket.Op.params() |> Map.drop([:project_id])
    project = Ket.Tenancy.get_project(opts[:target].project_id)

    with :ok <- Reach.check(actor, "insights:write", opts[:target]),
         {:ok, {old, new}} <- Digests.update_settings(project, patch) do
      changes =
        for k <- Map.keys(patch), into: %{}, do: {k, [old[to_string(k)], new[to_string(k)]]}

      {:ok, Settings.view(new), %{digest_settings: changes}}
    end
  end
end
