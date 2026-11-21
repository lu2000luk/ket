defmodule Ket.Ops.Exports.Cancel do
  @moduledoc "Op `exports.cancel` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.{Destination, Run}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsCancelInput",
      type: :object,
      properties: Map.put(Destination.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.cancel",
    summary: "Cancel an export run",
    description: """
    Cancels a pending or running export run; a running one stops before its next table. The window is not
    exported unless the run is retried with exports.retry.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Run,
    http: {:post, "/api/v1/environments/:env_id/exports/:id/cancel"},
    risk: :write,
    toolset: :exports,
    undo: {:inverse, "exports.retry"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "exr_01h455vb4pex5vsknk084sn02q",
          destination_id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          window_start: "2026-03-01T09:00:00.000000Z",
          window_end: "2026-03-01T10:00:00.000000Z",
          status: "cancelled",
          backfill: false,
          attempts: 1,
          tables: nil,
          error: nil,
          finished_at: "2026-03-01T10:00:00.000Z",
          created_at: "2026-03-01T10:00:00.000Z"
        },
        note: "cancel"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Ket.Pipelines.cancel_run(opts[:target], input.id),
         do: {:ok, Run.render(r), %{status: [nil, r.status]}}
  end
end
