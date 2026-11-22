defmodule Ket.Ops.ExportDestinations.Update do
  @moduledoc "Op `export_destinations.update` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsUpdateInput",
      type: :object,
      properties:
        Destination.env_property()
        |> Map.merge(Destination.fields())
        |> Map.put(:id, %Schema{type: :string, description: "`whk_` id"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.update",
    summary: "Update a batch export",
    description: """
    Changes a batch export's kind, url, credentials, region, tables, interval, format, compression, columns,
    filters, path_template, description or enabled flag; fields not passed are kept. The next windows use the new settings; windows already exported are not rewritten. Changing kind or the URL host drops the stored credentials unless new ones are passed in the same call.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:patch, "/api/v1/environments/:env_id/export_destinations/:id"},
    risk: :egress,
    toolset: :exports,
    sensitive_inputs: [:access_key_id, :secret_access_key],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "s3",
          url: "https://acme-analytics.s3.eu-west-1.amazonaws.com/ket",
          tables: ["events", "users"],
          interval: "hour",
          description: nil,
          enabled: false,
          next_window_at: "2026-03-01T11:00:00.000000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.drop(Ket.Op.params(input), [:id, :env_id])

    with {:ok, old} <- Ket.Pipelines.get_destination(opts[:target], input.id),
         {:ok, d} <- Ket.Pipelines.update_destination(opts[:target], input.id, attrs) do
      {:ok, Destination.render(d), Destination.changes(old, d, Map.keys(attrs))}
    end
  end
end
