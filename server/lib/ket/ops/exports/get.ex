defmodule Ket.Ops.Exports.Get do
  @moduledoc "Op `exports.get` (02 §12.1, §15): one export run."

  alias Ket.Ops.ExportDestinations.{Destination, Run}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsGetInput",
      type: :object,
      properties: Map.put(Destination.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.get",
    summary: "Get an export run",
    description:
      "Reads one export run: window, status, attempts, rows and files per table, or the error.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Run,
    http: {:get, "/api/v1/environments/:env_id/exports/:id"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "exr_01h455vb4pex5vsknk084sn02q",
          destination_id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          window_start: "2026-03-01T09:00:00.000000Z",
          window_end: "2026-03-01T10:00:00.000000Z",
          status: "succeeded",
          backfill: false,
          attempts: 1,
          tables: %{
            "events" => %{
              rows: 1200,
              files: ["exr_01h455vb4pex5vsknk084sn02q-0.parquet"],
              schema_hash: "9c1e"
            }
          },
          error: nil,
          finished_at: "2026-03-01T10:00:00.000Z",
          created_at: "2026-03-01T10:00:00.000Z"
        },
        note: "one run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Ket.Pipelines.get_run(opts[:target], input.id), do: {:ok, Run.render(r)}
  end
end
