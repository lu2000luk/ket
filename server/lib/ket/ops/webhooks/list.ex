defmodule Ket.Ops.Webhooks.List do
  @moduledoc "Op `webhooks.list` (08 §3.3)."

  alias Ket.Ops.Page
  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksListInput",
      type: :object,
      properties: Map.merge(Endpoint.scope_properties(), Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksListOutput",
      type: :object,
      properties: %{
        endpoints: %Schema{type: :array, items: Endpoint},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "webhooks.list",
    summary: "List webhook endpoints",
    description: """
    Lists the webhook endpoints of an environment (`env_id`) or the org-level ones (`org_id`), oldest first, `limit`
    per page (default 50; pass `next` as `after`). Secrets are never returned.
    """,
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/webhooks"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          endpoints: [
            %{
              id: "whk_01h455vb4pex5vsknk084sn02q",
              org_id: "org_01h455vb4pex5vsknk084sn02q",
              env_id: "env_01h455vb4pex5vsknk084sn02q",
              url: "https://hooks.example.com/ket",
              events: ["computed.updated"],
              description: nil,
              enabled: true,
              disabled_reason: nil,
              created_at: "2026-03-01T10:00:00.000Z",
              updated_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "an environment's endpoints"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {es, next}} <- Ket.Webhooks.page_endpoints(opts[:target], Page.opts(input)),
         do: {:ok, %{endpoints: Enum.map(es, &Endpoint.render/1), next: next}}
  end
end
