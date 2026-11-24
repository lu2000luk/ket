defmodule Ket.Ops.Flags.Toggle do
  @moduledoc "Op `flags.toggle` (05 §4.4 kill switch, §16)."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsToggleInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        enabled: %Schema{type: :boolean, description: "false = kill switch: serve off_variant"}
      },
      required: [:env_id, :key, :enabled],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.toggle",
    summary: "Turn a flag on or off in an environment",
    description: """
    Enables or disables a flag in one environment. A disabled flag serves its off_variant to everyone (kill
    switch); enabling it applies its rules again. Nothing else changes.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/toggle"},
    risk: :write,
    toolset: :flags,
    core: true,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", enabled: false},
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          name: "New checkout",
          description: nil,
          value_type: "boolean",
          variants: [%{key: "on", value: true}, %{key: "off", value: false}],
          value_schema: nil,
          enum_values: nil,
          lifecycle: "temporary",
          owner_member_id: nil,
          tags: [],
          expires_on: nil,
          client_visible: false,
          archived_at: nil,
          updated_at: "2026-03-01T10:00:00.000Z",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          version: 2,
          enabled: false,
          off_variant: "off",
          default_serve: %{variant: "off"},
          rules: [],
          targets: %{},
          prerequisites: [],
          bucket_by: "user",
          track_exposures: true,
          hook_enabled: false,
          allow_user_overrides: false,
          allow_script_control: false,
          locality: "local",
          updated_by: "mem_01h455vb4pex5vsknk084sn02q"
        },
        note: "kill switch"
      }
    ]

  # the kill switch never waits (incident speed, 05 §16); turning a flag on does
  @impl Ket.Op
  def approval_exempt?(input), do: input.enabled == false

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, old} <- Store.get(env_id, input.key),
         {:ok, new} <- Store.toggle(env_id, input.key, input.enabled, actor) do
      {:ok, EnvFlag.render(new), Definition.diff(old, new, [:enabled, :version])}
    end
  end
end
