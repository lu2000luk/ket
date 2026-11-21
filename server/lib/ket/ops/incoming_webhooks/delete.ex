defmodule Ket.Ops.IncomingWebhooks.Delete do
  @moduledoc "Op `incoming_webhooks.delete` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksDeleteInput",
      type: :object,
      properties: Map.put(Endpoint.env_property(), :id, %Schema{type: :string}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.delete",
    summary: "Delete an incoming webhook endpoint",
    description:
      "Deletes an incoming endpoint (soft delete): its URL answers 401 from then on. Queued requests still run.",
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:delete, "/api/v1/environments/:env_id/incoming-webhooks/:id"},
    risk: :destructive,
    toolset: :webhooks,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "stripe",
          scheme: "stripe",
          signature_header: nil,
          description: nil,
          enabled: true,
          url: "https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q",
          previous_secret_valid_until: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Ket.Webhooks.delete_incoming(opts[:target], input.id),
         do: {:ok, Endpoint.render(e), %{deleted: [false, true]}}
  end
end
