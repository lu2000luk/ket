defmodule Ket.Ops.IncomingWebhooks.List do
  @moduledoc "Op `incoming_webhooks.list` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksListInput",
      type: :object,
      properties: Map.merge(Endpoint.env_property(), Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksListOutput",
      type: :object,
      properties: %{
        endpoints: %Schema{type: :array, items: Endpoint},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.list",
    summary: "List incoming webhook endpoints",
    description: """
    Lists the incoming webhook endpoints of an environment, oldest first, `limit` per page (default 50; pass `next`
    as `after`). Secrets are never returned.
    """,
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/incoming-webhooks"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          endpoints: [
            %{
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
            }
          ],
          next: nil
        },
        note: "all endpoints"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {es, next}} <- Ket.Webhooks.page_incoming(opts[:target], Page.opts(input)),
         do: {:ok, %{endpoints: Enum.map(es, &Endpoint.render/1), next: next}}
  end
end
