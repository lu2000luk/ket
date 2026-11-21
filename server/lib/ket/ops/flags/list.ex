defmodule Ket.Ops.Flags.List do
  @moduledoc "Op `flags.list` (05 §16)."

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.EnvFlag
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        archived: %Schema{type: :boolean, description: "include archived flags"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListOutput",
      type: :object,
      properties: %{flags: %Schema{type: :array, items: EnvFlag}}
    })
  end

  use Ket.Op,
    name: "flags.list",
    summary: "List the flags of an environment",
    description: """
    Lists the project's flags with their state in this environment (same shape as flags.get), sorted by key.
    Archived flags only with archived: true.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags"},
    risk: :read,
    toolset: :flags,
    examples: [%{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"}, note: "live flags"}]

  @impl true
  def run(_actor, input, opts) do
    flags = Store.list(opts[:target].env_id, archived: input.archived == true)
    {:ok, %{flags: Enum.map(flags, &EnvFlag.render/1)}}
  end
end
