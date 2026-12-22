defmodule Ket.Ops.Peering.RequestCreate do
  @moduledoc "Op `peering.request_create` (21 §8.3): public, called by another Ket instance's `ket_peers.pair`."
  alias Ket.Ops.PeerGate
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.{Instance, Requests}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestCreateInput",
        %{
          instance_id: %Schema{
            type: :string,
            pattern: "^[A-Za-z0-9-]{8,64}$",
            description: "the asking instance's id"
          },
          name: %Schema{type: :string, minLength: 1, maxLength: 100},
          url: %Schema{
            type: :string,
            maxLength: 500,
            description: "its public URL, shown to the admin, never called"
          },
          version: %Schema{type: :string, maxLength: 50, nullable: true},
          # an old one gets 426 from the gate, not a schema error
          protocol: %Schema{type: :integer, minimum: 0},
          public_key: %Schema{
            type: :string,
            maxLength: 64,
            description: "its X25519 public key, base64: the share key comes back sealed to it"
          },
          requested: Schemas.scope_input()
        },
        [:instance_id, :name, :url, :public_key, :requested]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringRequestCreateOutput", %{
        id: Schemas.request_ref(),
        code: %Schema{type: :string, description: "the pairing code both admins compare"},
        nonce: %Schema{type: :string, description: "base64; the code is derived from it"},
        poll_secret: %Schema{
          type: :string,
          description: "sent back as the header `ket-poll-secret` of peering.request_status"
        },
        expires_at: Schemas.ts(),
        poll_after_s: %Schema{type: :integer},
        instance: %Schema{
          type: :object,
          properties: %{id: %Schema{type: :string}, name: %Schema{type: :string}}
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.request_create",
    summary: "Ask this instance for a pairing",
    description: """
    Called by another Ket instance (its ket_peers.pair), without credentials: files a pairing request with its id,
    name, public URL, X25519 public key and the scope it wants, and returns the pairing code, a poll secret and the
    expiry. An admin with shares:admin compares the code and approves. Refused while peering requests are off
    (peering_settings.update); at most 10 an hour per address and 50 pending on the instance.
    """,
    permission: "shares:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/requests"},
    risk: :write,
    toolset: :peering,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{
          instance_id: Schemas.ids().local_instance,
          name: "ket.partner.example",
          url: "https://ket.partner.example",
          version: "1.0.0",
          protocol: 1,
          public_key: "hSDwCYkwp1R0i33ctD73Wg2/Og0mOBr066SpjqqbTmo=",
          requested: %{data_kinds: ["events"], projects: ["shop"]}
        },
        output: %{
          id: Schemas.ids().request_id,
          code: "KET-7F3K-9QXT-2M8D",
          nonce: "nJ1m2pQ7r9sT4uVwXyZ0Ag==",
          poll_secret: "wJ8kq2N5vXyT0rL7bC3dF6hG9mP1sU4zA_eR-iKoQxY",
          expires_at: "2026-12-02T10:00:00.000000Z",
          poll_after_s: 5,
          instance: %{id: Schemas.ids().remote_instance, name: "ket.example.com"}
        },
        note: "events of the project `shop`"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{
      instance_id: input.instance_id,
      name: input.name,
      url: input.url,
      version: input.version,
      public_key: input.public_key,
      requested: Schemas.scope_map(input.requested)
    }

    with :ok <- PeerGate.protocol(input.protocol),
         {:ok, r, secrets} <- Requests.create(attrs, opts[:ip]) do
      # no org yet, so no audit row: the request itself is the record, its approval is audited
      {:ok,
       %{
         id: r.id,
         code: secrets.code,
         nonce: Base.encode64(r.nonce),
         poll_secret: secrets.poll_secret,
         expires_at: r.expires_at,
         poll_after_s: Instance.setting(:peering_poll_s),
         instance: %{id: Instance.id(), name: Instance.name()}
       }, :unchanged}
    end
  end
end

defmodule Ket.Ops.Peering.RequestStatus do
  @moduledoc "Op `peering.request_status` (21 §8.3): polled by the requester with its poll secret."
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.{Request, Requests}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringRequestStatusInput",
        %{
          request_id: Schemas.request_ref(),
          poll_secret: %Schema{
            type: :string,
            maxLength: 100,
            description: "sent as the header `ket-poll-secret`, never in the URL"
          }
        },
        [:request_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringRequestStatusOutput", %{
        id: Schemas.request_ref(),
        status: %Schema{type: :string, enum: Enum.map(Request.statuses(), &to_string/1)},
        reason: Schemas.nstr("why it was rejected"),
        expires_at: Schemas.ts(),
        sealed: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "once approved, the share key sealed to the requester: X25519, HKDF-SHA256, AES-256-GCM; `{v, epk, ct}` in base64"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.request_status",
    summary: "The state of a pairing request",
    description: """
    Polled by the requesting Ket instance with the poll secret of peering.request_create (header ket-poll-secret):
    pending, approved with the sealed share key, rejected with the reason, expired, or claimed once the requester
    connected (the sealed key is gone then). Any other caller gets 404.
    """,
    permission: "shares:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/peering/requests/:request_id"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    sensitive_inputs: [:poll_secret],
    examples: [
      %{
        input: %{request_id: Schemas.ids().request_id},
        output: %{
          id: Schemas.ids().request_id,
          status: "pending",
          reason: nil,
          expires_at: "2026-12-02T10:00:00.000000Z",
          sealed: nil
        },
        note: "nobody decided yet (the secret is a header)"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, r} <- Requests.status(input.request_id, input.poll_secret),
         do:
           {:ok,
            %{
              id: r.id,
              status: to_string(r.status),
              reason: r.reason,
              expires_at: r.expires_at,
              sealed: r.sealed
            }}
  end
end

defmodule Ket.Ops.Peering.Hello do
  @moduledoc "Op `peering.hello` (21 §8.4): the handshake, called with a share key."
  alias Ket.Analytics.Capabilities
  alias Ket.Ops.{PeerGate, PeerSchemas}
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.{Instance, Rows, Share, Shares}
  alias Ket.Scripts.Build
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringHelloInput",
        %{
          instance_id: %Schema{
            type: :string,
            pattern: "^[A-Za-z0-9-]{8,64}$",
            description: "the calling instance's id; the first one is pinned to the share"
          },
          name: %Schema{type: :string, maxLength: 100},
          ket_version: %Schema{type: :string, maxLength: 50},
          protocol: %Schema{
            type: :integer,
            minimum: 1,
            description: "the peering protocol it speaks"
          }
        },
        [:instance_id, :protocol]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringHelloOutput", %{
        instance_id: %Schema{type: :string},
        name: %Schema{type: :string},
        ket_version: %Schema{type: :string},
        peering_protocol: %Schema{type: :integer},
        min_protocol: %Schema{type: :integer, description: "the oldest protocol still served"},
        api_version: %Schema{type: :string, description: "the REST and script API date"},
        analytics_backend: %Schema{type: :string},
        analytics_capabilities: %Schema{type: :object, additionalProperties: true},
        share: %Schema{
          type: :object,
          properties: %{
            id: Schemas.share_ref(),
            name: %Schema{type: :string},
            data_kinds: Schemas.data_kinds(),
            filtered_kinds: Schemas.strings("data kinds of which only some rows are shared"),
            mode: Schemas.mode(),
            allow_destructive: %Schema{type: :boolean},
            push: Schemas.strings("what the peer may push"),
            pii: %Schema{type: :string, enum: ~w(masked raw)},
            sql: %Schema{type: :boolean},
            expires_at: Schemas.ts()
          }
        },
        limits: Schemas.limits(),
        environments: %Schema{
          type: :array,
          description: "the environments the share reaches",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              slug: %Schema{type: :string},
              name: %Schema{type: :string},
              kind: %Schema{type: :string},
              project_id: %Schema{type: :string},
              project_slug: %Schema{type: :string}
            }
          }
        },
        row_schemas: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "the row format version (`<major>.<minor>`) per shared data kind"
        },
        ops_hash: %Schema{
          type: :string,
          description: "changes when peering.ops would answer other Ops or schemas"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.hello",
    summary: "Handshake with this instance (share key)",
    description: """
    Called by the other Ket instance with its share key (ket_shr_): says who it is, and learns who this instance is,
    the peering protocol and API versions, the analytics backend and what its SQL dialect can do, what the share
    allows, its limits, the environments it reaches, the row format versions and a hash of the callable Ops. The first
    caller is pinned to the share; another instance id later gets peer_identity_changed until an admin resets it with
    ket_shares.update {reset_peer: true}. A protocol older than served gets 426 peer_upgrade_required.
    """,
    permission: "shares:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/peering/hello"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          instance_id: Schemas.ids().local_instance,
          protocol: 1,
          name: "ket.partner.example"
        },
        output: %{
          instance_id: Schemas.ids().remote_instance,
          name: "ket.example.com",
          ket_version: "1.0.0",
          peering_protocol: 1,
          min_protocol: 1,
          api_version: "2026-11",
          analytics_backend: "clickhouse",
          analytics_capabilities: %{},
          share: %{
            id: Schemas.ids().share_id,
            name: "partner reporting",
            data_kinds: ["events", "flags"],
            filtered_kinds: [],
            mode: "read",
            allow_destructive: false,
            push: [],
            pii: "masked",
            sql: false,
            expires_at: nil
          },
          limits: Schemas.share_example().limits,
          environments: [
            %{
              id: Schemas.ids().env_id,
              slug: "production",
              name: "Production",
              kind: "production",
              project_id: Schemas.ids().project_id,
              project_slug: "shop"
            }
          ],
          row_schemas: %{"events" => "1.0"},
          ops_hash: "9f2c4b6a81d3e5f70a1b2c3d4e5f6071"
        },
        note: "the first contact"
      }
    ]

  # `Ket.Ops.PeerGate` lets only share keys through
  @impl true
  def self_service?(actor, _input, _target), do: actor.kind == :peer

  @impl true
  def run(actor, input, _opts) do
    info =
      Map.reject(
        %{"name" => input.name, "ket_version" => input.ket_version},
        &(elem(&1, 1) == nil)
      )

    with :ok <- PeerGate.protocol(input.protocol),
         {:ok, share} <- Shares.handshake(actor.id, input.instance_id, info),
         do: {:ok, answer(share)}
  end

  defp answer(share) do
    {oldest, current} = Instance.protocols()
    caps = Ket.Analytics.capabilities()

    %{
      instance_id: Instance.id(),
      name: Instance.name(),
      ket_version: Instance.version(),
      peering_protocol: current,
      min_protocol: oldest,
      api_version: hd(Build.api_versions()),
      analytics_backend: to_string(Ket.Analytics.name()),
      analytics_capabilities: Capabilities.to_map(caps),
      share: %{
        id: share.id,
        name: share.name,
        data_kinds: share.data_kinds,
        filtered_kinds: share.row_filters |> Map.keys() |> Enum.sort(),
        mode: to_string(share.mode),
        allow_destructive: share.allow_destructive,
        push: share.push |> Map.keys() |> Enum.sort(),
        pii: to_string(share.pii),
        sql: share.sql,
        expires_at: share.expires_at
      },
      limits: Share.effective_limits(share),
      environments: Shares.environments(share),
      row_schemas: Map.take(Rows.versions(), share.data_kinds),
      ops_hash: share |> PeerGate.ops() |> PeerSchemas.list_hash()
    }
  end
end

defmodule Ket.Ops.Peering.OpSpec do
  @moduledoc false
  # one Op as a peer sees it (`Ket.Ops.PeerSchemas.spec/1`)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PeerOp",
    type: :object,
    properties: %{
      name: %Schema{type: :string},
      summary: %Schema{type: :string},
      description: %Schema{type: :string},
      risk: %Schema{type: :string, enum: ~w(read write destructive egress irreversible)},
      scope: %Schema{type: :string, enum: ~w(org project environment)},
      method: %Schema{type: :string},
      path: %Schema{type: :string},
      input_schema: %Schema{type: :object, additionalProperties: true},
      output_schema: %Schema{type: :object, additionalProperties: true},
      schema_hash: %Schema{
        type: :string,
        description: "of both schemas without their texts; sent with a call as `ket-op-schema`"
      }
    }
  })

  @doc false
  def example,
    do: %{
      name: "flags.get",
      summary: "Get a flag",
      description: "One flag by key.",
      risk: "read",
      scope: "project",
      method: "GET",
      path: "/api/v1/projects/:project_id/flags/:key",
      input_schema: %{
        "type" => "object",
        "properties" => %{"key" => %{"type" => "string"}},
        "required" => ["key"]
      },
      output_schema: %{"type" => "object"},
      schema_hash: "4b6a81d3e5f70a1b2c3d4e5f60719f2c"
    }
end

defmodule Ket.Ops.Peering.PeeringOps do
  @moduledoc "Op `peering.ops` (21 §8.4): the Ops a share allows, with their schemas."
  alias Ket.Ops.{Page, PeerGate, PeerSchemas}
  alias Ket.Ops.Peering.{OpSpec, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("PeeringOpsInput", Page.input(), []))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringOpsOutput", %{
        ops: %Schema{type: :array, items: OpSpec},
        ops_hash: %Schema{type: :string, description: "as in peering.hello"},
        next: Page.next()
      })
    )
  end

  use Ket.Op,
    name: "peering.ops",
    summary: "The Ops a share allows (share key)",
    description: """
    Called by the other Ket instance with its share key: every Op the share lets it call, by name, with the input and
    output as JSON Schema, risk, method and path, and a schema_hash. A call sends that hash as ket-op-schema; when the
    Op changed since and the input no longer fits, the answer is invalid_input with reason peer_schema_mismatch and
    the field paths. Paged with limit/after.
    """,
    permission: "shares:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/peering/ops"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{limit: 1},
        output: %{
          ops: [OpSpec.example()],
          ops_hash: "9f2c4b6a81d3e5f70a1b2c3d4e5f6071",
          next: "WyJmbGFncy5nZXQiXQ"
        },
        note: "the first of the flag Ops"
      }
    ]

  @impl true
  def self_service?(actor, _input, _target), do: actor.kind == :peer

  @impl true
  def run(actor, input, _opts) do
    ops = PeerGate.ops(actor.share)

    with {:ok, {page, next}} <- Ket.Repo.Page.list(ops, &[&1.name], input.limit, input.after),
         do:
           {:ok,
            %{
              ops: Enum.map(page, &PeerSchemas.spec/1),
              ops_hash: PeerSchemas.list_hash(ops),
              next: next
            }}
  end
end
