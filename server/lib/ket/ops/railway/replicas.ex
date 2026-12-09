defmodule Ket.Ops.Railway.ReplicasList do
  @moduledoc """
  Op `railway_replicas.list` (27 §12.2, §15): Ket's nodes and the replicas the `railway` strategy found, each with
  its cluster state.
  """
  alias Ket.Cluster.{NodeInfo, Railway}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  @joining_ms 60_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RailwayReplicasListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @nstr %Schema{type: :string, nullable: true}

    OpenApiSpex.schema(%{
      title: "RailwayReplicasListOutput",
      type: :object,
      properties: %{
        strategy: %Schema{
          type: :string,
          enum: ["none", "gossip", "k8s_dns", "epmd", "railway"],
          description: "the effective KET_CLUSTER_STRATEGY"
        },
        strategy_note: %Schema{
          type: :string,
          nullable: true,
          description: "why clustering is off on Railway (a local SQLite app DB or DuckDB)"
        },
        polled_at: %Schema{
          type: :integer,
          nullable: true,
          description: "last discovery poll of this node (ms); null without the railway strategy"
        },
        items: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              node: %Schema{type: :string, description: "Erlang node"},
              address: @nstr,
              replica_id: @nstr,
              region: @nstr,
              deployment_id: @nstr,
              roles: %Schema{type: :array, items: %Schema{type: :string}},
              state: %Schema{
                type: :string,
                enum: ["clustered", "joining", "not_clustered"],
                description:
                  "clustered: connected; joining: found < 60 s ago, not connected yet; not_clustered: found earlier, not connected"
              },
              self: %Schema{type: :boolean, description: "the node answering"},
              via: %Schema{
                type: :array,
                items: %Schema{type: :string, enum: ["dns", "heartbeat"]},
                description: "how the strategy found it (empty: connected otherwise)"
              },
              first_seen_at: %Schema{type: :integer, nullable: true},
              error: %Schema{
                type: :string,
                nullable: true,
                description: "last connect error"
              }
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "railway_replicas.list",
    summary: "Ket's replicas and their cluster state",
    description: """
    The nodes of this Ket cluster and the replicas the railway cluster strategy found over Railway private
    networking (DNS of RAILWAY_PRIVATE_DOMAIN and recent node heartbeats), sorted by node. Each has its Erlang node,
    private address, Railway replica id, region and deployment, roles and cluster state: clustered (connected),
    joining (found less than 60 s ago) or not_clustered (found earlier but not connected; error has the last
    connect error). strategy is the effective KET_CLUSTER_STRATEGY; strategy_note says why clustering is off on
    Railway (a local SQLite app DB or DuckDB run on one node only). Paged with limit/after.
    """,
    permission: "monitors:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/railway/replicas"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          strategy: "railway",
          strategy_note: nil,
          polled_at: 1_765_300_000_000,
          items: [
            %{
              node: "ket@10.250.0.4",
              address: "10.250.0.4",
              replica_id: "0f1e2d3c-4b5a-4968-8776-655443322110",
              region: "europe-west4-drams3a",
              deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
              roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
              state: "clustered",
              self: true,
              via: [],
              first_seen_at: nil,
              error: nil
            },
            %{
              node: "ket@10.250.0.7",
              address: "10.250.0.7",
              replica_id: nil,
              region: nil,
              deployment_id: nil,
              roles: [],
              state: "joining",
              self: false,
              via: ["dns"],
              first_seen_at: 1_765_299_990_000,
              error: "unreachable"
            }
          ],
          next: nil
        },
        note: "one replica clustered, a new one joining"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    boot = Application.get_env(:ket, :boot, [])
    snap = Railway.snapshot()
    items = rows(NodeInfo.all(), snap, System.system_time(:millisecond))
    {page, next} = page(items, Map.get(input, :limit) || 50, Map.get(input, :after))

    {:ok,
     %{
       strategy: to_string(boot[:cluster_strategy] || :none),
       strategy_note: boot[:cluster_strategy_note],
       polled_at: snap && snap.polled_at,
       items: page,
       next: next
     }}
  end

  @doc false
  # connected nodes with their published info, then the strategy's peers that are not connected
  def rows(infos, snap, now) do
    peers = Map.new((snap && snap.peers) || [], &{&1.node, &1})
    connected = MapSet.new([node() | Node.list()])

    clustered =
      for {n, info} <- infos, n in connected do
        p = peers[n] || %{}

        Map.merge(info, %{
          node: to_string(n),
          address: n |> to_string() |> String.split("@") |> List.last(),
          state: "clustered",
          self: n == node(),
          via: Map.get(p, :via, []),
          first_seen_at: Map.get(p, :first_seen_at),
          error: nil
        })
      end

    found =
      for {n, p} <- peers, n not in connected do
        %{
          node: to_string(n),
          address: p.address,
          replica_id: nil,
          region: nil,
          deployment_id: nil,
          roles: [],
          state: if(now - p.first_seen_at < @joining_ms, do: "joining", else: "not_clustered"),
          self: false,
          via: p.via,
          first_seen_at: p.first_seen_at,
          error: p.error
        }
      end

    Enum.sort_by(clustered ++ found, & &1.node)
  end

  defp page(items, limit, after_node) do
    rest = if after_node, do: Enum.drop_while(items, &(&1.node <= after_node)), else: items
    {page, more} = Enum.split(rest, limit)
    {page, if(more != [] and page != [], do: List.last(page).node)}
  end
end
