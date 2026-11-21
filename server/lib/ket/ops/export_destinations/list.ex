defmodule Ket.Ops.ExportDestinations.List do
  @moduledoc "Op `export_destinations.list` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsListInput",
      type: :object,
      properties: Map.merge(Destination.env_property(), Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsListOutput",
      type: :object,
      properties: %{
        destinations: %Schema{type: :array, items: Destination},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "export_destinations.list",
    summary: "List batch exports",
    description:
      "Lists the environment's batch exports, oldest first, paged with limit/after. Credentials are never returned.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/export_destinations"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{destinations: [Destination.example()], next: nil},
        note: "all destinations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ds, next}} <- Ket.Pipelines.page_destinations(opts[:target], Page.opts(input)),
         do: {:ok, %{destinations: Enum.map(ds, &Destination.render/1), next: next}}
  end
end
