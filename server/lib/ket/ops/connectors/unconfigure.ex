defmodule Ket.Ops.Connectors.Unconfigure do
  @moduledoc "Op `connectors.unconfigure` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.{Connector, EnvConfig}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsUnconfigureInput",
      type: :object,
      properties: Map.merge(Connector.env_property(), Connector.id_property()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.unconfigure",
    summary: "Remove an app-DB connector's environment config",
    description:
      "Removes a connector's target and credentials in one environment; its pools there drain and calls answer unavailable (not_configured). The connector stays in the project.",
    permission: "connectors:write",
    scope: :environment,
    input: Input,
    output: EnvConfig,
    http: {:delete, "/api/v1/environments/:env_id/connectors/:id/config"},
    risk: :destructive,
    toolset: :connectors,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "main"},
        output: EnvConfig.example(),
        note: "unconfigure staging"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, _c, e} <- Ket.Connectors.unconfigure(opts[:target], input.id),
         do: {:ok, EnvConfig.render(e), %{configured: [true, false]}}
  end
end
