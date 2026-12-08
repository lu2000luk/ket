defmodule Ket.Ops.Messaging.SuppressionsList do
  @moduledoc "Op `suppressions.list` (05 §2.3, §11.3 step 5)."

  alias Ket.Messaging.Suppressions
  alias Ket.Ops.Messaging.{Schemas, Suppression}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SuppressionsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env_id(),
          channel: Schemas.channel(),
          reason: %Schema{type: :string, enum: Suppressions.reasons()},
          address: %Schema{
            type: :string,
            maxLength: 320,
            description: "look up one address (matched by hash)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SuppressionsListOutput",
      type: :object,
      properties: %{suppressions: %Schema{type: :array, items: Suppression}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "suppressions.list",
    summary: "List suppressed addresses",
    description: """
    Lists the environment's suppression list, newest first: addresses no message goes to on a channel (hard_bounce
    and complaint from provider callbacks, unsubscribe_all, manual, invalid). Only the sha256 of the normalized
    (trimmed, lowercased) address is stored; pass address to check one. Marketing sends skip every entry;
    transactional sends skip hard_bounce, complaint and unsubscribe_all; operational sends skip none. limit per page
    (default 50; pass next as after).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/suppressions"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), address: "bounced@example.com"},
        output: %{suppressions: [Suppression.example()], next: nil},
        note: "is this address suppressed?"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o = Page.opts(input) ++ [channel: input.channel, reason: input.reason, address: input.address]

    with {:ok, {rows, next}} <- Suppressions.page(opts[:target].env_id, o),
         do: {:ok, %{suppressions: Enum.map(rows, &Suppression.render/1), next: next}}
  end
end

defmodule Ket.Ops.Messaging.SuppressionsAdd do
  @moduledoc "Op `suppressions.add` (05 §2.3)."

  alias Ket.Messaging.Suppressions
  alias Ket.Ops.Messaging.{Schemas, Suppression}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SuppressionsAddInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        channel: %Schema{type: :string, enum: ~w(email), description: "default email"},
        address: %Schema{type: :string, minLength: 3, maxLength: 320},
        reason: %Schema{
          type: :string,
          enum: ~w(manual invalid unsubscribe_all),
          description: "default manual"
        }
      },
      required: [:env_id, :address],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "suppressions.add",
    summary: "Suppress an address",
    description: """
    Adds an address to the environment's suppression list (manual by default; invalid; unsubscribe_all also stops
    transactional mail). An address already listed keeps its first reason. Only its hash is stored.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Suppression,
    http: {:post, "/api/v1/environments/:env_id/suppressions"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    undo: {:inverse, "suppressions.remove"},
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), address: "bounced@example.com", reason: "manual"},
        output: Map.put(Suppression.example(), :reason, "manual"),
        note: "stop mailing an address"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    channel = input.channel || "email"
    hash = Ket.Messaging.address_hash(input.address)

    with :ok <- Suppressions.add(env_id, channel, input.address, input.reason || "manual") do
      s = Suppressions.lookup(env_id, channel, hash)
      {:ok, Suppression.render(s), %{suppressed: [nil, s.reason]}}
    end
  end
end

defmodule Ket.Ops.Messaging.SuppressionsRemove do
  @moduledoc "Op `suppressions.remove` (05 §2.3)."

  alias Ket.Messaging.Suppressions
  alias Ket.Ops.Messaging.{Schemas, Suppression}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SuppressionsRemoveInput",
      type: :object,
      properties: %{
        env_id: Schemas.env_id(),
        channel: %Schema{type: :string, enum: ~w(email), description: "default email"},
        address: %Schema{type: :string, minLength: 3, maxLength: 320}
      },
      required: [:env_id, :address],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "suppressions.remove",
    summary: "Unsuppress an address",
    description: """
    Removes an address from the suppression list so messages reach it again (for example after a fixed mailbox or
    a complaint the user withdrew). not_found when it is not listed. Removing a hard bounce risks sender reputation.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Suppression,
    http: {:post, "/api/v1/environments/:env_id/suppressions/remove"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :messaging,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: Schemas.env_example(), address: "bounced@example.com"},
        output: Suppression.example(),
        note: "the entry that was removed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <-
           Suppressions.remove(
             opts[:target].env_id,
             input.channel || "email",
             input.address
           ),
         do: {:ok, Suppression.render(s), %{suppressed: [s.reason, nil]}}
  end
end
