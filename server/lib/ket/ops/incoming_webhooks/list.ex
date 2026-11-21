defmodule Ket.Ops.IncomingWebhooks.List do
  @moduledoc "Op `incoming_webhooks.list` (03 §6.2)."

  alias Ket.Ops.IncomingWebhooks.Endpoint

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksListInput",
      type: :object,
      properties: Endpoint.env_property(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.list",
    summary: "List incoming webhook endpoints",
    description:
      "Lists the incoming webhook endpoints of an environment, oldest first. Secrets are never returned.",
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Endpoint,
    http: {:get, "/api/v1/environments/:env_id/incoming-webhooks"},
    risk: :read,
    toolset: :webhooks,
    examples: [%{input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"}, note: "all endpoints"}]

  @impl true
  def run(_actor, _input, opts),
    do:
      {:ok, %{endpoints: Enum.map(Ket.Webhooks.list_incoming(opts[:target]), &Endpoint.render/1)}}
end
