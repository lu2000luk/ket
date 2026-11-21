defmodule Ket.Ops.Flags.Get do
  @moduledoc "Op `flags.get` (05 §16)."

  alias Ket.Flags.Store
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
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:get, "/api/v1/environments/:env_id/flags/:key"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"}, note: "by key"}
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Store.get(opts[:target].env_id, input.key),
         do: {:ok, EnvFlag.render(f)}
  end
end
