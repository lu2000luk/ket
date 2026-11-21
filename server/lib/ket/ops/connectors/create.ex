defmodule Ket.Ops.Connectors.Create do
  @moduledoc "Op `connectors.create` (03 §12.1, §18)."

  alias Ket.Ops.Connectors.Connector
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Connectors.Connector, as: Cnn

    OpenApiSpex.schema(%{
      title: "ConnectorsCreateInput",
      type: :object,
      properties:
        Map.merge(Connector.project_property(), %{
          name: %Schema{
            type: :string,
            maxLength: 63,
            description: "a-z first, then a-z 0-9 _ -; scripts call utils.app.db(name)"
          },
          kind: %Schema{
            type: :string,
            enum: Enum.map(Cnn.kinds(), &to_string/1),
            description:
              "postgres and redis run today; mysql, mongodb, sqlite, clickhouse, http with #56"
          },
          description: %Schema{type: :string, maxLength: 1000}
        }),
      required: [:project_id, :name, :kind],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "connectors.create",
    summary: "Create an app-DB connector",
    description: """
    Creates a project connector: a name (the same in every environment, used by scripts as utils.app.db(name)
    and by connectors.query) and a kind (postgres, redis; mysql, mongodb, sqlite, clickhouse and http are stored
    but answer unavailable until their drivers exist). Point it at a database per environment with
    connectors.configure.
    """,
    permission: "connectors:write",
    scope: :project,
    input: Input,
    output: Connector,
    http: {:post, "/api/v1/projects/:project_id/connectors"},
    risk: :write,
    toolset: :connectors,
    undo: {:inverse, "connectors.delete"},
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", name: "main", kind: "postgres"},
        output: Connector.example(),
        note: "the app's Postgres"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.delete(Ket.Op.params(input), :project_id)

    with {:ok, c} <- Ket.Connectors.create(opts[:target], attrs),
         do: {:ok, Connector.render(c), Connector.changes(nil, c, Map.keys(attrs))}
  end
end
