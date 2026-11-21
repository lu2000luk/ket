defmodule Ket.Ops.Exports.List do
  @moduledoc "Op `exports.list` (02 §12.1, §15): export runs of the environment."

  alias Ket.Ops.ExportDestinations.{Destination, Run}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsListInput",
      type: :object,
      properties:
        Destination.env_property()
        |> Map.merge(Page.input())
        |> Map.put(:destination_id, %Schema{
          type: :string,
          description: "only this destination (`whk_`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsListOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: Run}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "exports.list",
    summary: "List export runs",
    description: """
    The export runs of the environment, newest window first, paged with limit (default 50, at most 200) and
    after: window, status (pending, running, succeeded, failed, cancelled), attempts, rows and files per table,
    or the error.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/exports"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          runs: [
            Run.example(%{
              status: "succeeded",
              attempts: 1,
              tables: %{
                "events" => %{
                  rows: 1200,
                  files: ["exr_01h455vb4pex5vsknk084sn02q-0.parquet"],
                  schema_hash: "9c1e"
                }
              },
              finished_at: "2026-03-01T10:12:00.000Z"
            })
          ],
          next: nil
        },
        note: "recent runs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {runs, next}} <-
           Ket.Pipelines.page_runs(opts[:target], input.destination_id, Page.opts(input)),
         do: {:ok, %{runs: Enum.map(runs, &Run.render/1), next: next}}
  end
end
