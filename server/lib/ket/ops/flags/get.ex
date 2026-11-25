defmodule Ket.Ops.Flags.Get do
  @moduledoc "Op `flags.get` (05 §16)."

  alias Ket.Flags.{Lifecycle, Store}
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property()
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.get",
    summary: "Get a flag in an environment",
    description: """
    Returns a flag's definition (value type, variants) and its state in the environment: enabled, off_variant,
    default_serve, rules with their KEX source (expr) and compiled KIR (kir), targets, prerequisites, bucket_by,
    locality and version. Archived flags are returned too (archived_at set).
    """,
    permission: "flags:read",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:get, "/api/v1/environments/:env_id/flags/:key"},
    risk: :read,
    toolset: :flags,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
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
          version: 1,
          enabled: true,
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
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Store.get(opts[:target].env_id, input.key),
         do: {:ok, EnvFlag.render(f, Lifecycle.statuses(opts[:target].project_id))}
  end
end
