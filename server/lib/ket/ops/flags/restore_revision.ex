defmodule Ket.Ops.Flags.RestoreRevision do
  @moduledoc "Op `flags.restore_revision` (05 §16): an earlier env state of a flag put back as a new version."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsRestoreRevisionInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        version: %Schema{type: :integer, minimum: 1, description: "the state version to restore"}
      },
      required: [:env_id, :key, :version],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.restore_revision",
    summary: "Restore an earlier state of a flag in an environment",
    description: """
    Puts the flag's state of an earlier version (see flags.list_revisions) back in this environment: enabled,
    rules, targets, prerequisites and switches as they were. It is written as a new version, so the history is
    kept and the restore itself can be undone the same way. Preview with flags.dry_run (revision).
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/revisions/:version/restore"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", version: 7},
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
        note: "roll back to version 7"
      }
    ]

  @fields [:enabled, :version | Ket.Flags.Check.state_fields()]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, old} <- Store.get(env_id, input.key),
         {:ok, new} <- Store.restore_revision(env_id, input.key, input.version, actor) do
      {:ok, EnvFlag.render(new),
       Map.put(Definition.diff(old, new, @fields), :restored_version, [nil, input.version])}
    end
  end
end
