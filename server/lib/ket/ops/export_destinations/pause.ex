defmodule Ket.Ops.ExportDestinations.Pause do
  @moduledoc "Op `export_destinations.pause` (02 §12.1): stop scheduling a batch export."

  alias Ket.Ops.ExportDestinations.Destination

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsPauseInput",
      type: :object,
      properties: Destination.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.pause",
    summary: "Pause a batch export",
    description: """
    Stops scheduling new windows of a batch export (enabled becomes false). Runs already queued still run; cancel
    them with exports.cancel. export_destinations.resume restarts it and catches up the paused windows.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:post, "/api/v1/environments/:env_id/export_destinations/:id/pause"},
    risk: :write,
    toolset: :exports,
    idempotent: true,
    undo: {:inverse, "export_destinations.resume"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: Destination.example(%{enabled: false}),
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Ket.Pipelines.pause_destination(opts[:target], input.id),
         do: {:ok, Destination.render(d), %{enabled: [nil, false]}}
  end
end
