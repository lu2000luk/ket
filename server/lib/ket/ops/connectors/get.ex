defmodule Ket.Ops.Connectors.Get do
  @moduledoc "Op `connectors.get` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.{Connector, EnvConfig}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsGetInput",
      type: :object,
      properties: Map.merge(Connector.project_property(), Connector.id_property()),
      required: [:project_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.get",
    summary: "Get an app-DB connector",
    description: """
    Reads one connector (by cnn_ id or name) with its config in every environment: settings, mode, pool limits,
    status and last test, the credentials' username and fingerprint (never the secret) and this node's circuit
    breaker state.
    """,
    permission: "connectors:read",
    scope: :project,
    input: Input,
    output: Connector,
    http: {:get, "/api/v1/projects/:project_id/connectors/:id"},
    risk: :read,
    toolset: :connectors,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "main"},
        output: Connector.example(%{environments: [EnvConfig.example()]}),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <- Ket.Connectors.get(opts[:target], input.id),
         do: {:ok, Connector.render(c, Ket.Connectors.configs(c))}
  end
end
