defmodule Ket.Ops.Exports.Retry do
  @moduledoc "Op `exports.retry` (02 §12.1): runs a failed or cancelled window again."

  alias Ket.Ops.ExportDestinations.{Destination, Run}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsRetryInput",
      type: :object,
      properties: Map.put(Destination.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.retry",
    summary: "Retry an export run",
    description: """
    Queues a failed or cancelled export run again. It exports the same window to the same file names, so files a
    previous attempt wrote are overwritten, not duplicated.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Run,
    http: {:post, "/api/v1/environments/:env_id/exports/:id/retry"},
    risk: :egress,
    toolset: :exports,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02q"},
        note: "retry a failed window"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Ket.Pipelines.retry_run(opts[:target], input.id),
         do: {:ok, Run.render(r), %{status: [nil, r.status]}}
  end
end
