defmodule Ket.Ops.Exports.List do
  @moduledoc "Op `exports.list` (02 §12.1, §15): export runs of the environment."

  alias Ket.Ops.ExportDestinations.{Destination, Run}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsListInput",
      type: :object,
      properties:
        Map.merge(Destination.env_property(), %{
          destination_id: %Schema{type: :string, description: "only this destination (`whk_`)"},
          limit: %Schema{type: :integer, minimum: 1, maximum: 100}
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
      properties: %{runs: %Schema{type: :array, items: Run}}
    })
  end

  use Ket.Op,
    name: "exports.list",
    summary: "List export runs",
    description: """
    The newest export runs of the environment (default 50, at most 100), newest window first: window, status
    (pending, running, succeeded, failed, cancelled), attempts, rows and files per table, or the error.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/exports"},
    risk: :read,
    toolset: :exports,
    examples: [%{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"}, note: "recent runs"}]

  @impl true
  def run(_actor, input, opts) do
    runs = Ket.Pipelines.list_runs(opts[:target], input.destination_id, input.limit || 50)
    {:ok, %{runs: Enum.map(runs, &Run.render/1)}}
  end
end
