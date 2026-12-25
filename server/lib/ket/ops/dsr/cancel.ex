defmodule Ket.Ops.Dsr.Cancel do
  @moduledoc "Op `dsr.cancel` (06 §5.6.1, §7): cancels a request not started yet, or withdraws an objection."

  alias Ket.Compliance.DSR
  alias Ket.Ops.Dsr.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrCancelInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`dsr_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dsr.cancel",
    summary: "Cancel a data subject request",
    description: """
    Cancels a data subject request that has not started its work yet (status received or resolving), or withdraws
    an object, restrict, opt_out_sale or limit_sensitive request at any time: the person's new data is accepted and
    used again (a withdrawn opt-out leaves the consent record of marketing denied until their next choice). An
    erasure or export that is already running cannot be undone (conflict). Returns the request with status canceled.
    Agents need a human confirmation (withdrawing an objection resumes processing of the person's data).
    """,
    permission: "dsr:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr/:id/cancel"},
    risk: :write,
    confirm: :always,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "dsr_01h455vb4pex5vsknk084sn02q"},
        output: Item.example(%{type: "object", status: "canceled", tasks: []}),
        note: "withdraw an objection to processing"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- DSR.cancel(opts[:target].env_id, input.id),
         do: {:ok, Item.view(r, opts), %{status: [nil, "canceled"], dsr_id: [nil, r.id]}}
  end
end
