defmodule Ket.Ops.Flags.CopyState do
  @moduledoc "Op `flags.copy_state` (05 §16): one environment's state of a flag copied into another."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCopyStateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Target environment id (`env_...`)"},
        from_env_id: %Schema{type: :string, description: "Source environment id, same project"},
        key: Definition.key_property()
      },
      required: [:env_id, :from_env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.copy_state",
    summary: "Copy a flag's targeting from one environment to another",
    description: """
    Copies a flag's whole state (enabled, off_variant, default_serve, rules, targets incl. uploaded target sets,
    prerequisites, bucket_by and the switches) from from_env_id into env_id (both of one project); the target
    gets a new version. Needs flags:read on the source and flags:write on the target. Preview it with
    flags.dry_run (from_env_id) or compare first with flags.diff (other_env_id).
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/copy"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          from_env_id: "env_01h455vb4pex5vsknk084sn02r",
          key: "new-checkout"
        },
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
          version: 8,
          enabled: true,
          off_variant: "off",
          default_serve: %{variant: "off"},
          rules: [],
          targets: %{},
          prerequisites: [],
          bucket_by: "user",
          track_exposures: true,
          hook_enabled: false,
          allow_user_overrides: true,
          allow_script_control: false,
          locality: "local",
          updated_by: "mem_01h455vb4pex5vsknk084sn02q"
        },
        note: "promote staging targeting to production"
      }
    ]

  @fields [:enabled, :version | Ket.Flags.Check.state_fields()]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with :ok <- Definition.can_read(actor, t, input.from_env_id, input.key),
         {:ok, old} <- Store.get(t.env_id, input.key),
         {:ok, new} <- Store.copy_state(input.from_env_id, t.env_id, input.key, actor) do
      {:ok, EnvFlag.render(new),
       Map.put(Definition.diff(old, new, @fields), :from_env_id, [nil, input.from_env_id])}
    end
  end
end
