defmodule Ket.Ops.Peering.PeerView do
  @moduledoc false
  # the other instance behind a `ket` integration, as of the last handshake
  require OpenApiSpex
  alias Ket.Ops.Peering.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KetPeer",
    type: :object,
    properties: %{
      integration_id: %Schema{type: :string},
      instance_id: Schemas.nstr("the pinned instance id"),
      name: Schemas.nstr(),
      ket_version: Schemas.nstr(),
      peering_protocol: %Schema{type: :integer, nullable: true},
      api_version: Schemas.nstr(),
      analytics_backend: Schemas.nstr(),
      share: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "what the other side shares: data_kinds, filtered_kinds, mode, push, pii, sql, expires_at"
      },
      limits: %Schema{type: :object, nullable: true, additionalProperties: true},
      environments: %Schema{
        type: :array,
        items: %Schema{type: :object, additionalProperties: true},
        description: "the remote environments the share reaches"
      },
      kinds_unsupported:
        Schemas.strings("data kinds whose row format is newer than this Ket reads: upgrade it"),
      seen_instance_id:
        Schemas.nstr("another instance answered at the address: confirm it or fix the URL"),
      pinned_at: Schemas.ts(),
      last_handshake_at: Schemas.ts(),
      schemas_at: Schemas.ts("when the cached Op schemas were read"),
      error_code: Schemas.nstr(),
      error: Schemas.nstr("why the last handshake failed")
    }
  })

  @doc false
  def render(id, nil), do: render(%Ket.Peering.Peer{integration_id: id})
  def render(_id, peer), do: render(peer)

  @doc false
  def render(peer) do
    h = peer.hello

    peer
    |> Map.take(~w(integration_id instance_id name kinds_unsupported seen_instance_id pinned_at
      last_handshake_at schemas_at error_code error)a)
    |> Map.merge(%{
      ket_version: h["ket_version"],
      peering_protocol: h["peering_protocol"],
      api_version: h["api_version"],
      analytics_backend: h["analytics_backend"],
      share: h["share"],
      limits: h["limits"],
      environments: h["environments"] || []
    })
  end

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          integration_id: Schemas.ids().integration_id,
          instance_id: Schemas.ids().remote_instance,
          name: "ket.example.com",
          ket_version: "1.0.0",
          peering_protocol: 1,
          api_version: "2026-11",
          analytics_backend: "clickhouse",
          share: %{"data_kinds" => ["events", "flags"], "mode" => "read"},
          limits: %{"requests_per_min" => 600},
          environments: [%{"slug" => "production", "project_slug" => "shop"}],
          kinds_unsupported: [],
          seen_instance_id: nil,
          pinned_at: Schemas.ts_example(),
          last_handshake_at: Schemas.ts_example(),
          schemas_at: Schemas.ts_example(),
          error_code: nil,
          error: nil
        },
        over
      )

  @doc false
  # the `ket` integration `ref` visible from the environment
  def integration(target, ref) do
    case Ket.Integrations.get(target, ref) do
      {:ok, %{kind: "ket"} = i} ->
        {:ok, i}

      {:ok, i} ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "#{i.name} is a #{i.kind} integration, not another Ket instance"
         )}

      error ->
        error
    end
  end
end

defmodule Ket.Ops.Peering.PairingView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Pairing
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KetPairing",
    type: :object,
    properties: %{
      id: Schemas.request_ref(),
      status: %Schema{type: :string, enum: Enum.map(Pairing.statuses(), &to_string/1)},
      code: %Schema{
        type: :string,
        description: "read this out to the other admin, who compares it before approving"
      },
      name: %Schema{type: :string, description: "the integration it becomes"},
      remote: %Schema{
        type: :object,
        properties: %{
          url: %Schema{type: :string},
          name: Schemas.nstr(),
          instance_id: Schemas.nstr()
        }
      },
      requested: %Schema{type: :object, properties: Schemas.scope_props()},
      integration_id: Schemas.nstr("once connected"),
      error:
        Schemas.nstr("why it ended, or what the last poll ran into (it goes on until it expires)"),
      expires_at: Schemas.ts(),
      created_at: Schemas.ts()
    }
  })

  @doc false
  def render(p),
    do: %{
      id: p.id,
      status: to_string(p.status),
      code: p.code,
      name: p.name,
      remote: %{url: p.remote_url, name: p.remote_name, instance_id: p.remote_instance_id},
      requested: Schemas.requested(p.requested),
      integration_id: p.integration_id,
      error: p.error,
      expires_at: p.expires_at,
      created_at: p.inserted_at
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: Schemas.ids().request_id,
          status: "pending",
          code: "KET-7F3K-9QXT-2M8D",
          name: "partner",
          remote: %{
            url: "https://ket.example.com",
            name: "ket.example.com",
            instance_id: Schemas.ids().remote_instance
          },
          requested: Schemas.scope_example(),
          integration_id: nil,
          error: nil,
          expires_at: "2026-12-02T10:00:00.000000Z",
          created_at: Schemas.ts_example()
        },
        over
      )
end

defmodule Ket.Ops.Peering.PeersPair do
  @moduledoc "Op `ket_peers.pair` (21 §8.3): asks another Ket instance to share data with this one."
  alias Ket.Ops.Peering.{PairingView, Schemas}
  alias Ket.Peering.Peers

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "KetPeersPairInput",
        Map.merge(Schemas.env(), %{
          remote_url: %Schema{
            type: :string,
            maxLength: 500,
            description: "the other instance's address, e.g. https://ket.example.com"
          },
          name: %Schema{
            type: :string,
            pattern: "^[a-z0-9][a-z0-9_-]{0,62}$",
            description:
              "name of the integration it becomes (lower case, digits, - and _), used by scripts"
          },
          requested: Schemas.scope_input()
        }),
        [:env_id, :remote_url, :name, :requested]
      )
    )
  end

  use Ket.Op,
    name: "ket_peers.pair",
    summary: "Ask another Ket instance to share data",
    description: """
    Starts a pairing with the Ket instance at remote_url: sends this instance's id, name and public URL with the
    wanted scope (projects and envs of the other side by slug or id, data_kinds, mode, ops, push, duration_s) and
    returns the pairing code. Tell the code to an admin of the other instance, who compares it and approves, maybe
    with less. Then the ket integration `name` appears in this environment by itself, usually within 5 seconds. Follow it
    with ket_peers.pair_status. The other instance must be taking requests (peering_settings.update there). With a
    copied share key, create the integration instead (integrations.create, kind ket).
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: PairingView,
    http: {:post, "/api/v1/environments/:env_id/ket_peers/pair"},
    risk: :write,
    confirm: :production,
    toolset: :peering,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          remote_url: "https://ket.example.com",
          name: "partner",
          requested: %{
            projects: ["shop"],
            envs: ["production"],
            data_kinds: ["events", "flags"],
            mode: "read"
          }
        },
        output: PairingView.example(),
        note: "events and flags of the other side's shop"
      }
    ]

  @impl true
  # the other instance is asked outside the write transaction
  def prepare(_actor, input, opts) do
    with :ok <- Peers.free(opts[:target], input.name),
         {:ok, asked} <- ask(input),
         do: {:ok, Keyword.put(opts, :asked, asked)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, asked} <- if(opts[:asked], do: {:ok, opts[:asked]}, else: ask(input)),
         {:ok, p} <- Peers.start(opts[:target], input.name, asked, Schemas.by(actor)),
         do:
           {:ok, PairingView.render(p),
            %{
              remote_url: [nil, p.remote_url],
              name: [nil, p.name],
              requested: [nil, p.requested]
            }}
  end

  defp ask(input), do: Peers.request(input.remote_url, Schemas.scope_map(input.requested))
end

defmodule Ket.Ops.Peering.PeersPairStatus do
  @moduledoc "Op `ket_peers.pair_status` (21 §8.3)."
  alias Ket.Ops.Peering.{PairingView, Schemas}
  alias Ket.Peering.Peers

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetPeersPairStatusInput",
        Map.put(Schemas.env(), :pairing_id, Schemas.request_ref()),
        [:env_id, :pairing_id]
      )
    )
  end

  use Ket.Op,
    name: "ket_peers.pair_status",
    summary: "The state of a pairing this instance started",
    description: """
    A pairing started with ket_peers.pair: pending (with the code to tell the other admin), connected with the
    integration_id, rejected with the reason, expired after 24 hours, or failed with the error. This instance asks
    the other one every 5 seconds by itself; reading this does not call it.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: PairingView,
    http: {:get, "/api/v1/environments/:env_id/ket_peers/pairings/:pairing_id"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, pairing_id: Schemas.ids().request_id},
        output:
          PairingView.example(%{
            status: "connected",
            integration_id: Schemas.ids().integration_id
          }),
        note: "approved"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, p} <- Peers.pairing(input.env_id, input.pairing_id),
         do: {:ok, PairingView.render(p)}
  end
end

defmodule Ket.Ops.Peering.PeersPairings do
  @moduledoc "Op `ket_peers.pairings` (21 §8.3, §16)."
  alias Ket.Ops.Page
  alias Ket.Ops.Peering.{PairingView, Schemas}
  alias Ket.Peering.Peers
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetPeersPairingsInput",
        Page.input()
        |> Map.merge(Schemas.env())
        |> Map.put(:pending, %Schema{
          type: :boolean,
          description: "only the pairings that still wait for the other admin (default false)"
        }),
        [:env_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("KetPeersPairingsOutput", %{
        pairings: %Schema{type: :array, items: PairingView},
        next: Page.next()
      })
    )
  end

  use Ket.Op,
    name: "ket_peers.pairings",
    summary: "List the pairings this environment started",
    description: """
    The pairings started in this environment with ket_peers.pair, newest first, paged with limit/after: each with its
    code, the other instance, what was asked for and the state ket_peers.pair_status shows. pending: true gives only
    those that still wait for an admin of the other instance.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ket_peers/pairings"},
    risk: :read,
    toolset: :peering,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, pending: true},
        output: %{pairings: [PairingView.example()], next: nil},
        note: "one pairing waits"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    opts = [{:open, input.pending} | Page.opts(input)]

    with {:ok, {rows, next}} <- Peers.pairings(input.env_id, opts),
         do: {:ok, %{pairings: Enum.map(rows, &PairingView.render/1), next: next}}
  end
end

defmodule Ket.Ops.Peering.PeersHandshake do
  @moduledoc "Op `ket_peers.handshake` (21 §8.4)."
  alias Ket.{Authz, Error}
  alias Ket.Ops.Peering.{PeerView, Schemas}
  alias Ket.Peering.Peers

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(
      Schemas.input(
        "KetPeersHandshakeInput",
        Map.merge(Schemas.env(), %{
          integration: Schemas.integration_ref(),
          confirm_instance_id: %Schema{
            type: :string,
            maxLength: 64,
            description:
              "pin this instance, the seen_instance_id of peer_identity_changed (the other side was reinstalled)"
          }
        }),
        [:env_id, :integration]
      )
    )
  end

  use Ket.Op,
    name: "ket_peers.handshake",
    summary: "Handshake with a connected Ket instance now",
    description: """
    Calls the other instance behind a ket integration: checks that it is still the pinned one and speaks a common
    protocol, and refreshes what it shares, its limits, environments and Op schemas. Ket does this by itself every
    hour and after an error; use it right after the other admin changed the share. When another instance answers
    (peer_identity_changed) nothing is sent or changed until an admin calls it with confirm_instance_id:
    the id it saw.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: PeerView,
    http: {:post, "/api/v1/environments/:env_id/ket_peers/:integration/handshake"},
    risk: :write,
    toolset: :peering,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, integration: "partner"},
        output: PeerView.example(),
        note: "the other admin shared more"
      }
    ]

  # calls the other instance and keeps the answer, a failure too: the write transaction would roll that back
  @impl true
  def prepare(actor, input, opts) do
    with {:ok, peer} <- handshake(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :peer_row, peer)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, peer} <-
           if(opts[:peer_row],
             do: {:ok, opts[:peer_row]},
             else: handshake(actor, input, opts[:target])
           ) do
      {:ok, PeerView.render(peer),
       %{
         instance_id: [nil, peer.instance_id],
         confirm_instance_id: [nil, input.confirm_instance_id]
       }}
    end
  end

  defp handshake(actor, input, target) do
    with {:ok, i} <- PeerView.integration(target, input.integration),
         :ok <- owner(input.confirm_instance_id, actor, i),
         do: Peers.handshake(i, target.env_id, force: true, confirm: input.confirm_instance_id)
  end

  # confirming changes the peer for every environment that sees the integration
  defp owner(id, actor, i) when is_binary(id) do
    perm = if i.project_id, do: "integrations:write", else: "integrations:admin"
    level = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

    if Authz.can?(actor, perm, level),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "confirming the identity of a shared integration needs #{perm} where it is installed",
           %{permission: perm}
         )}
  end

  defp owner(_confirm, _actor, _i), do: :ok
end

defmodule Ket.Ops.Peering.PeersOps do
  @moduledoc "Op `ket_peers.ops` (21 §8.4): the cached Ops of a peer."
  alias Ket.Ops.Page
  alias Ket.Ops.Peering.{Calls, OpSpec, PeerView, Schemas}
  alias Ket.Peering.Peers
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "KetPeersOpsInput",
        "Op name"
        |> Page.search_input()
        |> Map.merge(Schemas.env())
        |> Map.merge(%{
          integration: Schemas.integration_ref(),
          schemas: %Schema{
            type: :boolean,
            description: "with each Op's description, input_schema and output_schema"
          }
        }),
        [:env_id, :integration]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("KetPeersOpsOutput", %{
        peer: PeerView,
        ops: %Schema{type: :array, items: OpSpec},
        next: Page.next()
      })
    )
  end

  use Ket.Op,
    name: "ket_peers.ops",
    summary: "What a connected Ket instance shares and which Ops it allows",
    description: """
    The other instance behind a ket integration as of the last handshake (peer: its name, version, share, limits,
    environments, and error when the handshake fails) and the Ops it lets this one call, by name, from the local
    cache: risk (a read unknown to this version counts as write), method, path and schema_hash; schemas: true adds descriptions and JSON Schemas. q searches the names;
    paged with limit/after. The schemas are the other side's version. Refresh with ket_peers.handshake.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ket_peers/:integration/ops"},
    risk: :read,
    toolset: :peering,
    page_items: :ops,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, integration: "partner", q: "flags"},
        output: %{
          peer: PeerView.example(),
          ops: [Map.drop(OpSpec.example(), [:description, :input_schema, :output_schema])],
          next: nil
        },
        note: "the flag Ops of the partner"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- PeerView.integration(opts[:target], input.integration),
         {:ok, {rows, next}} <- Peers.ops(i.id, Page.opts(input)) do
      {:ok,
       %{
         peer: PeerView.render(i.id, Peers.get(i.id)),
         ops:
           Enum.map(rows, fn %{spec: s} ->
             op(Map.put(s, "risk", Calls.risk(s)), input.schemas == true)
           end),
         next: next
       }}
    end
  end

  defp op(spec, true), do: spec
  defp op(spec, _), do: Map.drop(spec, ~w(description input_schema output_schema))
end
