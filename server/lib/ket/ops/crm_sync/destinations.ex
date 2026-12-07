defmodule Ket.Ops.CrmSync.DestinationsCreate do
  @moduledoc "Op `sync_destinations.create` (05 §14.3, R-28)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsCreateInput",
      type: :object,
      properties:
        Map.merge(D.env(), %{
          name: %Schema{type: :string, minLength: 1, maxLength: 100},
          kind: %Schema{type: :string, enum: D.kinds()},
          config: D.config(),
          secrets: D.secrets()
        }),
      required: [:env_id, :name, :kind],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsCreateOutput",
      type: :object,
      properties:
        Map.put(D.schema().properties, :signing_secret, %Schema{
          type: :string,
          nullable: true,
          description: "webhook only: the generated signing secret, shown once"
        })
    })
  end

  use Ket.Op,
    name: "sync_destinations.create",
    summary: "Connect a CRM or webhook for CRM sync",
    description: """
    Connects a CRM sync destination of the environment: kind webhook (signed reverse-ETL POSTs of adds, updates and
    removes), hubspot (private-app token), salesforce (OAuth refresh token or JWT bearer on the org URL), intercom
    (access token) or twenty (API key; cloud or self-hosted base_url). Credentials go in `secrets`, are write-only
    and never returned; a webhook without signing_secret gets one, shown once in the output. Check it with
    sync_destinations.test, then sync cohorts to it with audiences.create_sync.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sync_destinations"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "sync_destinations.remove"},
    sensitive_inputs: [:secrets],
    secret_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "HubSpot",
          kind: "hubspot",
          secrets: %{"token" => "pat-na1-00000000-0000-0000-0000-000000000000"}
        },
        output: D.example(%{signing_secret: nil}),
        note: "a HubSpot private app"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{name: input.name, kind: input.kind, config: input.config, secrets: input.secrets}

    with {:ok, d, generated} <- Sync.create_destination(opts[:target], attrs) do
      {:ok, d |> D.render() |> Map.put(:signing_secret, generated),
       %{name: [nil, d.name], kind: [nil, to_string(d.kind)], config: [nil, d.config]}}
    end
  end
end

defmodule Ket.Ops.CrmSync.DestinationsUpdate do
  @moduledoc "Op `sync_destinations.update` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsUpdateInput",
      type: :object,
      properties:
        Map.merge(D.id_input(), %{
          name: %Schema{type: :string, minLength: 1, maxLength: 100},
          config: D.config(),
          secrets: D.secrets()
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sync_destinations.update",
    summary: "Update a CRM sync destination",
    description: """
    Renames a destination or changes its config and credentials. config and secrets are merged into the stored
    ones (a null value removes a field); the kind cannot change. Changed config or credentials clear verified_at:
    run sync_destinations.test again.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: D,
    http: {:patch, "/api/v1/environments/:env_id/sync_destinations/:id"},
    risk: :write,
    toolset: :messaging,
    sensitive_inputs: [:secrets],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "sdn_01h455vb4pex5vsknk084sn02q",
          config: %{"rate_per_s" => 5}
        },
        output: D.example(%{config: %{"rate_per_s" => 5}}),
        note: "slow down to 5 requests per second"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, old} <- Sync.get_destination(t, input.id),
         {:ok, d} <-
           Sync.update_destination(t, input.id, %{
             name: input.name,
             config: input.config,
             secrets: input.secrets
           }) do
      {:ok, D.render(d), %{name: [old.name, d.name], config: [old.config, d.config]}}
    end
  end
end

defmodule Ket.Ops.CrmSync.DestinationsTest do
  @moduledoc "Op `sync_destinations.test` (05 §14.3): credentials and permissions with one harmless read."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsTestInput",
      type: :object,
      properties: D.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        error: %Schema{type: :string, nullable: true},
        latency_ms: %Schema{type: :integer},
        info: %Schema{
          type: :object,
          additionalProperties: true,
          description: "salesforce: daily_api_max, daily_api_remaining; intercom: app"
        },
        verified_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "sync_destinations.test",
    summary: "Test a CRM sync destination",
    description: """
    Connects with the stored credentials (Salesforce: the OAuth token exchange) and makes one harmless read:
    HubSpot and Twenty read one contact/person, Salesforce its API limits (the daily quota comes back in info),
    Intercom /me, a webhook gets a signed POST with test: true and empty lists. A failed check is a successful
    call with ok false and the error (never the credentials). Success sets verified_at.
    """,
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sync_destinations/:id/test"},
    risk: :egress,
    confirm: :always,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "sdn_01h455vb4pex5vsknk084sn02q"},
        output: %{
          ok: true,
          error: nil,
          latency_ms: 180,
          info: %{"daily_api_max" => 100_000, "daily_api_remaining" => 99_120},
          verified_at: "2026-03-01T10:00:00.000Z"
        },
        note: "a Salesforce org"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Sync.test_destination(opts[:target], input.id)
end

defmodule Ket.Ops.CrmSync.DestinationsRemove do
  @moduledoc "Op `sync_destinations.remove` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsRemoveInput",
      type: :object,
      properties: D.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sync_destinations.remove",
    summary: "Remove a CRM sync destination",
    description:
      "Removes a destination and forgets its credentials (soft delete). Refused (conflict) while a sync writes to it: delete those with audiences.delete_sync first. Remote data stays.",
    permission: "messaging:admin",
    scope: :environment,
    input: Input,
    output: D,
    http: {:delete, "/api/v1/environments/:env_id/sync_destinations/:id"},
    risk: :destructive,
    toolset: :messaging,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "sdn_01h455vb4pex5vsknk084sn02q"},
        output: D.example(),
        note: "remove"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Sync.remove_destination(opts[:target], input.id),
         do: {:ok, D.render(d), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.CrmSync.DestinationsGet do
  @moduledoc "Op `sync_destinations.get` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsGetInput",
      type: :object,
      properties: D.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sync_destinations.get",
    summary: "Get a CRM sync destination",
    description:
      "Reads one CRM sync destination: kind, config, which credential fields are set (never their values), verified_at.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: D,
    http: {:get, "/api/v1/environments/:env_id/sync_destinations/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "sdn_01h455vb4pex5vsknk084sn02q"},
        output: D.example(),
        note: "one destination"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Sync.get_destination(opts[:target], input.id),
         do: {:ok, D.render(d)}
  end
end

defmodule Ket.Ops.CrmSync.DestinationsList do
  @moduledoc "Op `sync_destinations.list` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsListInput",
      type: :object,
      properties:
        D.env()
        |> Map.merge(Page.input())
        |> Map.put(:kind, %Schema{type: :string, enum: D.kinds()}),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SyncDestinationsListOutput",
      type: :object,
      properties: %{destinations: %Schema{type: :array, items: D}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "sync_destinations.list",
    summary: "List CRM sync destinations",
    description:
      "Lists the environment's CRM sync destinations (webhook, hubspot, salesforce, intercom, twenty), oldest first, optionally of one kind; paged with limit/after. Credentials are never returned.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/sync_destinations"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{destinations: [D.example()], next: nil},
        note: "all destinations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ds, next}} <-
           Sync.page_destinations(
             opts[:target],
             Keyword.put(Page.opts(input), :kind, input.kind)
           ),
         do: {:ok, %{destinations: Enum.map(ds, &D.render/1), next: next}}
  end
end
