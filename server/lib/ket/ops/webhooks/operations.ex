defmodule Ket.Ops.Webhooks.Redeliver do
  @moduledoc "Op `webhooks.redeliver` (08 §3.3): manual redelivery of one stored delivery."
  alias Ket.Ops.Webhooks.{Delivery, Endpoint}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksRedeliverInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          id: %Schema{type: :string, description: "`whk_` endpoint id"},
          delivery_id: %Schema{type: :string, description: "`wdl_` delivery id"}
        }),
      required: [:org_id, :id, :delivery_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "webhooks.redeliver",
    summary: "Redeliver a webhook",
    description: """
    Sends a stored delivery of the endpoint again, whatever its status: it goes back to pending with its attempts
    reset and follows the normal retry schedule. The body and webhook-id are the original ones (receivers dedupe on
    webhook-id), the timestamp and signature are new. A disabled endpoint is conflict: re-enable it first.
    """,
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Delivery,
    http: {:post, "/api/v1/orgs/:org_id/webhooks/:id/deliveries/:delivery_id/redeliver"},
    risk: :egress,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          delivery_id: "wdl_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "wdl_01h455vb4pex5vsknk084sn02q",
          endpoint_id: "whk_01h455vb4pex5vsknk084sn02q",
          type: "computed.updated",
          status: "succeeded",
          attempts: 1,
          response_status: 200,
          response_body: "ok",
          error: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          last_attempt_at: "2026-03-01T10:00:01.000Z"
        },
        note: "send it again"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Ket.Webhooks.redeliver(opts[:target], input.id, input.delivery_id),
         do: {:ok, Delivery.render(d), %{delivery_id: [nil, d.id]}}
  end
end

defmodule Ket.Ops.Webhooks.EventTypes do
  @moduledoc "Op `webhooks.event_types` (08 §3.3): the outbound event type catalog."
  alias Ket.Ops.Webhooks.Endpoint

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksEventTypesInput",
      type: :object,
      properties: Endpoint.scope_properties(),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksEventTypesOutput",
      type: :object,
      properties: %{},
      description: "{event_types: [{type, scope, subscribable, description, example}]}"
    })
  end

  use Ket.Op,
    name: "webhooks.event_types",
    summary: "List webhook event types",
    description: """
    Every event type Ket sends to webhook endpoints: its scope (`environment`, or `org` for member.*, project.*,
    environment.* and sso.connection_changed, which only org-level endpoints receive), whether an endpoint of the
    given scope (`env_id`, or none for org-level) can subscribe to it in `events`, what triggers it and an example
    `data.object`. Every body is the same envelope: id (the webhook-id), type, api_version, created_at, org_id,
    project_id, env_id (both null on org events), actor and data.object (plus data.changes on some).
    """,
    permission: "pipelines:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/webhooks/event-types"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          event_types: [
            %{
              type: "computed.updated",
              scope: "environment",
              subscribable: true,
              description: "A computed value changed.",
              example: %{id: "cmp_01h455vb4pex5vsknk084sn02q", value: 42}
            }
          ]
        },
        note: "the catalog"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{event_types: Ket.Webhooks.event_type_catalog(opts[:target].env_id)}}
end

defmodule Ket.Ops.Webhooks.Preview do
  @moduledoc "Op `webhooks.preview` (08 §3.3): the request a delivery would make, without sending it."
  alias Ket.Ops.Webhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksPreviewInput",
      type: :object,
      properties:
        Map.merge(Endpoint.scope_properties(), %{
          id: %Schema{type: :string, description: "`whk_` endpoint id"},
          type: %Schema{type: :string, description: "event type, see webhooks.event_types"},
          object: %Schema{
            type: :object,
            description: "data.object to render (default: the type's example)"
          }
        }),
      required: [:org_id, :id, :type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "WebhooksPreviewOutput",
      type: :object,
      properties: %{},
      description: "{url, method, headers, body, subscribed, signed_with, secret?}"
    })
  end

  use Ket.Op,
    name: "webhooks.preview",
    summary: "Preview a webhook request",
    description: """
    Renders the exact request a delivery of `type` to the endpoint would make, without sending anything: URL,
    method, headers (webhook-id, webhook-timestamp, webhook-signature) and the JSON body with the type's example
    object or the given `object`. `subscribed` tells whether the endpoint receives that type. The type's example
    is signed with the endpoint's secret (`signed_with: "endpoint"`) so a receiver's verification can be tested;
    a given `object`, and every agent or MCP caller, gets a signature made with a throwaway secret returned as
    `secret` (`signed_with: "throwaway"`), so preview never signs an arbitrary body with the real key.
    """,
    # defense in depth beside the throwaway secret: write permission, audited, approval for models
    permission: "pipelines:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/webhooks/:id/preview"},
    risk: :write,
    confirm: :always,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          type: "computed.updated"
        },
        output: %{
          url: "https://example.com/hooks/ket",
          method: "POST",
          headers: %{
            "content-type" => "application/json",
            "user-agent" => "Ket-Webhooks/1",
            "webhook-id" => "wdl_01h455vb4pex5vsknk084sn02q",
            "webhook-timestamp" => "1772359200",
            "webhook-signature" => "v1,Zm9vYmFy"
          },
          body: "{\"type\":\"computed.updated\",\"data\":{\"object\":{\"value\":42}}}",
          subscribed: true,
          signed_with: "endpoint"
        },
        note: "what computed.updated looks like"
      }
    ]

  @impl true
  def run(actor, input, opts),
    do:
      Ket.Webhooks.preview(opts[:target], input.id, input.type, input.object,
        endpoint_key: not Ket.Actor.model?(actor)
      )
end

defmodule Ket.Ops.IncomingWebhooks.Deliveries do
  @moduledoc "Op `incoming_webhooks.deliveries` (03 §10.1): an incoming endpoint's delivery log."
  alias Ket.Ops.IncomingWebhooks.Endpoint
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksDeliveriesInput",
      type: :object,
      properties:
        Map.merge(Endpoint.env_property(), %{
          id: %Schema{type: :string, description: "`whk_` id"},
          status: %Schema{type: :string, enum: ["received", "duplicate", "rejected"]},
          limit: %Schema{type: :integer, minimum: 1, maximum: 100}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksDeliveriesOutput",
      type: :object,
      properties: %{},
      description:
        "{deliveries: [{id, status, reason, ip, body_bytes, job_id, replay_of, received_at}]}"
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.deliveries",
    summary: "List incoming webhook deliveries",
    description: """
    The newest requests to an incoming endpoint (default 50, at most 100; optionally one status): received (a job
    ran the handlers), duplicate (a redelivery inside the provider's window, acknowledged without a second run) or
    rejected with the reason (source_ip, missing_signature, stale_timestamp, bad_signature, payload_too_large,
    invalid_body), the client IP and body size. Bodies and headers are never logged; replay a received one with
    incoming_webhooks.replay. Kept KET_WEBHOOK_DELIVERY_RETENTION_DAYS (30 by default).
    """,
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/incoming-webhooks/:id/deliveries"},
    risk: :read,
    toolset: :webhooks,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "whk_01h455vb4pex5vsknk084sn02q"},
        output: %{
          deliveries: [
            %{
              id: "wdl_01h455vb4pex5vsknk084sn02q",
              status: "received",
              reason: nil,
              ip: "203.0.113.7",
              body_bytes: 512,
              job_id: 1001,
              replay_of: nil,
              received_at: "2026-03-01T10:00:00.000Z"
            }
          ]
        },
        note: "recent requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    status = input.status && String.to_existing_atom(input.status)

    with {:ok, ds} <-
           Ket.Webhooks.list_incoming_deliveries(opts[:target], input.id,
             limit: input.limit,
             status: status
           ),
         do: {:ok, %{deliveries: Enum.map(ds, &render/1)}}
  end

  @doc false
  def render(d),
    do:
      d
      |> Map.take([:id, :status, :reason, :ip, :body_bytes, :job_id, :replay_of])
      |> Map.put(:received_at, d.inserted_at)
end

defmodule Ket.Ops.IncomingWebhooks.Replay do
  @moduledoc "Op `incoming_webhooks.replay` (03 §10.1): runs a received request's handlers again."
  alias Ket.Ops.IncomingWebhooks.{Deliveries, Endpoint}
  alias Ket.Scripts.Jobs.WebhookReceive
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksReplayInput",
      type: :object,
      properties:
        Map.merge(Endpoint.env_property(), %{
          id: %Schema{type: :string, description: "`whk_` id"},
          delivery_id: %Schema{type: :string, description: "`wdl_` id of a received delivery"}
        }),
      required: [:env_id, :id, :delivery_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IncomingWebhooksReplayOutput",
      type: :object,
      properties: %{},
      description: "the new delivery log row {id, status, job_id, replay_of, received_at}"
    })
  end

  use Ket.Op,
    name: "incoming_webhooks.replay",
    summary: "Replay an incoming webhook",
    description: """
    Runs the environment's webhooks.receive handlers again for a request the endpoint received, with the stored
    body and headers (kept 7 days with its job), as a new job with a new idempotency key: use it after fixing a
    handler. The handlers see the same ctx.webhook; signature checks are not repeated. Returns the new delivery log
    row (replay_of names the original). Older or rejected requests are not_found or gone.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Output,
    http:
      {:post, "/api/v1/environments/:env_id/incoming-webhooks/:id/deliveries/:delivery_id/replay"},
    risk: :write,
    toolset: :webhooks,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          delivery_id: "wdl_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "wdl_01h455vb4pex5vsknk084sn02r",
          status: "received",
          job_id: 1002,
          replay_of: "wdl_01h455vb4pex5vsknk084sn02q",
          received_at: "2026-03-01T10:10:00.000Z"
        },
        note: "run the handlers again"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e, d, args} <-
           Ket.Webhooks.replay_source(opts[:target], input.id, input.delivery_id),
         # no dedupe key: a replay is meant to run again
         {:ok, job} <- WebhookReceive.enqueue(Map.delete(args, "dedupe"), nil),
         {:ok, row} <-
           Ket.Webhooks.log_incoming(e, :received,
             job_id: job.id,
             replay_of: d.id,
             bytes: d.body_bytes,
             ip: d.ip
           ) do
      {:ok, Deliveries.render(row), %{delivery_id: [nil, row.id], replay_of: [nil, d.id]}}
    else
      :error -> {:error, Ket.Error.new(:unavailable, "could not record the replay")}
      error -> error
    end
  end
end
