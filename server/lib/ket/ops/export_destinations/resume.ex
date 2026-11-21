defmodule Ket.Ops.ExportDestinations.Resume do
  @moduledoc "Op `export_destinations.resume` (02 §12.1): restart a paused batch export."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsResumeInput",
      type: :object,
      properties:
        Map.put(Destination.id_input(), :skip_paused, %Schema{
          type: :boolean,
          description:
            "true: start at the current window, the paused windows are not exported (default false: catch up)"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.resume",
    summary: "Resume a batch export",
    description: """
    Restarts scheduling of a paused batch export (enabled becomes true). By default the windows missed while
    paused are exported too (48 per 5-minute tick); skip_paused: true starts at the current window instead (the
    skipped windows can still be exported with exports.backfill).
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:post, "/api/v1/environments/:env_id/export_destinations/:id/resume"},
    risk: :egress,
    toolset: :exports,
    idempotent: true,
    undo: {:inverse, "export_destinations.pause"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: Destination.example(),
        note: "resume and catch up"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <-
           Ket.Pipelines.resume_destination(opts[:target], input.id,
             skip_paused: input.skip_paused == true
           ),
         do: {:ok, Destination.render(d), %{enabled: [nil, true]}}
  end
end
