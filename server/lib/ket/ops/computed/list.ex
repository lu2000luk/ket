defmodule Ket.Ops.Computed.List do
  @moduledoc "Op `computed.list` (02 §15)."

  alias Ket.Ops.Computed.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedListInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "computed.list",
    summary: "List computed keys",
    description: """
    Lists the computed key definitions of the environment's project (key, scope, visibility, ttl, webhook), sorted by
    key. Read a value with computed.get.
    """,
    permission: "computed:read",
    scope: :environment,
    input: Input,
    output: Definition,
    http: {:get, "/api/v1/environments/:env_id/computed"},
    risk: :read,
    toolset: :computed,
    examples: [%{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"}, note: "every key"}]

  @impl true
  def run(_actor, _input, opts) do
    defs = Ket.Computed.list_definitions(opts[:target].project_id)
    {:ok, %{definitions: Enum.map(defs, &Definition.render/1)}}
  end
end
