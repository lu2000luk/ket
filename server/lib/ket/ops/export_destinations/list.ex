defmodule Ket.Ops.ExportDestinations.List do
  @moduledoc "Op `export_destinations.list` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsListInput",
      type: :object,
      properties: Destination.env_property(),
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
      properties: %{destinations: %Schema{type: :array, items: Destination}}
    })
  end

  use Ket.Op,
    name: "export_destinations.list",
    summary: "List batch exports",
    description:
      "Lists the environment's batch exports, oldest first. Credentials are never returned.",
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
        output: %{
          destinations: [
            %{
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
            }
          ]
        },
        note: "all destinations"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do:
      {:ok,
       %{
         destinations:
           opts[:target] |> Ket.Pipelines.list_destinations() |> Enum.map(&Destination.render/1)
       }}
end
