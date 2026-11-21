defmodule Ket.Ops.ExportDestinations.Get do
  @moduledoc "Op `export_destinations.get` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsGetInput",
      type: :object,
      properties: Map.put(Destination.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.get",
    summary: "Get a batch export",
    description:
      "Reads one batch export (kind, url, tables, interval, enabled, next window). Credentials are never returned.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:get, "/api/v1/environments/:env_id/export_destinations/:id"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "s3",
          url: "https://acme-analytics.s3.eu-west-1.amazonaws.com/ket",
          tables: ["events", "users"],
          interval: "hour",
          description: nil,
          enabled: true,
          next_window_at: "2026-03-01T11:00:00.000000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "one destination"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Ket.Pipelines.get_destination(opts[:target], input.id),
         do: {:ok, Destination.render(d)}
  end
end
