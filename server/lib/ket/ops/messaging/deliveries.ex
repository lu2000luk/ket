defmodule Ket.Ops.Messaging.DeliveriesList do
  @moduledoc "Op `deliveries.list` (05 §11.3 step 12)."

  alias Ket.Messaging.{Deliveries, Send}
  alias Ket.Ops.Messaging.{Delivery, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DeliveriesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          user_id: %Schema{type: :string, description: "`usr_` id"},
          status: %Schema{type: :string, enum: Deliveries.statuses()},
          channel: Schemas.channel(),
          source: %Schema{type: :string, enum: Send.sources()},
          connection_id: %Schema{type: :string, description: "`chn_` id"},
          run_id: %Schema{type: :string, description: "`bcr_` id: one broadcast run's deliveries"},
          variant: %Schema{type: :string, maxLength: 64, description: "a broadcast variant key"},
          template_id: %Schema{type: :string, description: "`tpl_` id"},
          journey_id: %Schema{type: :string, description: "`jrn_` id (a journey or broadcast)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DeliveriesListOutput",
      type: :object,
      properties: %{deliveries: %Schema{type: :array, items: Delivery}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "deliveries.list",
    summary: "List message deliveries",
    description: """
    Lists the environment's delivery log, newest first: one row per message to one user with its channel,
    provider, category, current status (queued, deferred, suppressed, sent, failed, delivered, opened, clicked,
    bounced, complained, unsubscribed), reason (why it was suppressed, deferred or failed) and status history.
    Filters: user_id, status, channel, source, connection_id, run_id (a broadcast run), variant, template_id and
    journey_id (a journey or broadcast). limit per page (default 50; pass next as after).
    Message bodies are not returned.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/deliveries"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), status: "suppressed"},
        output: %{
          deliveries: [
            Delivery.example(%{
              status: "suppressed",
              reason: "cap",
              provider_message_id: nil,
              attempts: 0,
              sent_at: nil,
              history: [%{status: "suppressed", reason: "cap", at: "2026-03-01T10:00:00.000Z"}],
              updated_at: "2026-03-01T10:00:00.000Z"
            })
          ],
          next: nil
        },
        note: "sends a frequency cap dropped"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters =
      Map.take(input, [
        :user_id,
        :status,
        :channel,
        :source,
        :connection_id,
        :run_id,
        :variant,
        :template_id,
        :journey_id
      ])

    with {:ok, {ds, next}} <-
           Deliveries.page(opts[:target].env_id, filters, Page.opts(input)),
         do: {:ok, %{deliveries: Enum.map(ds, &Delivery.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.DeliveriesGet do
  @moduledoc "Op `deliveries.get` (05 §11.3 step 12)."

  alias Ket.Messaging.Deliveries
  alias Ket.Ops.Messaging.{Delivery, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DeliveriesGetInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        id: %Schema{type: :string, description: "`dlv_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "deliveries.get",
    summary: "Read one message delivery",
    description: """
    Reads one delivery with its status history (each status change with its reason and time, oldest first, at most
    50). Use it to see why a message was suppressed, deferred or failed, or what the provider reported after it was
    sent.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Delivery,
    http: {:get, "/api/v1/environments/:env_id/deliveries/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), id: "dlv_01h455vb4pex5vsknk084sn02q"},
        output: Delivery.example(),
        note: "a delivered newsletter"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Deliveries.get(opts[:target].env_id, input.id),
         do: {:ok, Delivery.render(d)}
  end
end
