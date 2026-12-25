defmodule Ket.Ops.Dsr.UpdateStatus do
  @moduledoc "Op `dsr.update_status` (14 §14.1, §21): moves a member-worked request (manual, appeal)."

  alias Ket.Compliance.DSR
  alias Ket.Ops.Dsr.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrUpdateStatusInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`dsr_` id"},
        status: %Schema{type: :string, enum: ~w(processing complete rejected)},
        note: %Schema{
          type: :string,
          maxLength: 4_000,
          description: "the outcome in words; a requester of a data request form gets it"
        }
      },
      required: [:env_id, :id, :status],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dsr.update_status",
    summary: "Move a manual data subject request",
    description: """
    Moves a request members work by hand to processing, complete or rejected: manual and appeal requests, and
    corrections whose answer maps to no profile property (options.manual is true). complete and rejected are final, and
    tell the requester with note when the request came from a data request form. Any other request runs by itself
    (conflict).
    """,
    permission: "dsr:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr/:id/status"},
    risk: :egress,
    confirm: :always,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "dsr_01h455vb4pex5vsknk084sn02q",
          status: "complete",
          note: "We corrected your invoice address."
        },
        output:
          Item.example(%{
            type: "manual",
            status: "complete",
            tasks: [],
            options: %{"manual" => true, "note" => "We corrected your invoice address."}
          }),
        note: "close a manual request"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- DSR.update_status(opts[:target].env_id, input.id, input.status, input.note),
         do: {:ok, Item.view(r, opts), %{status: [nil, r.status], dsr_id: [nil, r.id]}}
  end
end
