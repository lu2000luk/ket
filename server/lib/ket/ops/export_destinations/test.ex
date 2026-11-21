defmodule Ket.Ops.ExportDestinations.Test do
  @moduledoc "Op `export_destinations.test` (02 §12.1): write and remove a probe object at a destination."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsTestInput",
      type: :object,
      properties: Destination.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean, description: "the probe was written"},
        path: %Schema{
          type: :string,
          nullable: true,
          description: "the probe's path under the prefix (null for http)"
        },
        removed: %Schema{
          type: :boolean,
          description: "the probe was deleted again (s3, gcs, azure; file and http cannot)"
        },
        error: %Schema{type: :string, nullable: true},
        latency_ms: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "export_destinations.test",
    summary: "Test a batch export destination",
    description: """
    Checks a destination end to end: the egress guard, then ClickHouse writes a tiny probe object
    (<url>/_ket_probe/<random>.json; for http one JSON line POSTed to the url) with the stored credentials, then
    Ket deletes it (s3/gcs SigV4, azure Shared Key; a file probe stays). Returns ok, removed and the error text
    (credentials redacted); a failed probe is still a successful call with ok false.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/export_destinations/:id/test"},
    # :read so the probe (network time) runs outside a write transaction; it stores nothing. Models still need
    # a human approval (confirm: :always) because ClickHouse sends a request to the destination.
    risk: :egress,
    confirm: :always,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          ok: true,
          path: "_ket_probe/3f9a1c0b7d2e4a61.json",
          removed: true,
          error: nil,
          latency_ms: 240
        },
        note: "probe a bucket"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Ket.Pipelines.test_destination(opts[:target], input.id)
end
