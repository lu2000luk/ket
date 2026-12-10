defmodule Ket.Ops.Railway.ReplicasList do
  @moduledoc """
  Op `railway_replicas.list` (27 §12.2, §15): Ket's nodes and the replicas the `railway` strategy found, each with
  its cluster state, merged with Railway's instance list as the poller last stored it on Ket's replica monitors
  (`Ket.Railway.Monitors.own_replicas/1`): a node gets its replica monitor and Railway status, and a running replica
  that no node answers for is listed as `joining` or `not_clustered` (`via: ["railway"]`). No Railway API call.
  """
  alias Ket.Cluster.{NodeInfo, Railway}
  alias Ket.Ops.Page
  alias Ket.Railway.Monitors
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
              node: %Schema{
                type: :string,
                nullable: true,
                description: "Erlang node; null for a Railway replica no node answers for"
              },
              address: @nstr,
              hostname: @nstr,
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
                items: %Schema{type: :string, enum: ["dns", "heartbeat", "railway"]},
                description:
                  "how it was found: the strategy's DNS or heartbeats, or Railway's instance list (empty: connected otherwise)"
              },
              monitor_id: %Schema{
                type: :string,
                nullable: true,
                description: "the replica's KRM monitor (`krm_`) on the Nodes page"
              },
              monitor_name: @nstr,
              railway_status: %Schema{
                type: :string,
                nullable: true,
                description: "Railway's instance status (RUNNING, INITIALIZING, CRASHED, ...)"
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
    connect error). Merged with Railway's instance list as last polled: monitor_id/monitor_name name the replica's
    KRM monitor (Nodes page), railway_status its instance status, and a running replica no node answers for is
    listed with node null and via ["railway"]. strategy is the effective KET_CLUSTER_STRATEGY; strategy_note says
    why clustering is off on Railway (a local SQLite app DB or DuckDB run on one node only). Paged with limit/after
    (pass next as after).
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
              hostname: "7f3c2a1b9e0d",
              replica_id: "0f1e2d3c-4b5a-4968-8776-655443322110",
              region: "europe-west4-drams3a",
              deployment_id: "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d",
              roles: ["edge", "api", "query", "ai", "scripts", "jobs", "state"],
              state: "clustered",
              self: true,
              via: [],
              first_seen_at: nil,
              error: nil,
              monitor_id: "krm_01h455vb4pex5vsknk084sn02r",
              monitor_name: "ket@7f3c2a1b9e0d",
              railway_status: "RUNNING"
            },
            %{
              node: "ket@10.250.0.7",
              address: "10.250.0.7",
              hostname: nil,
              replica_id: nil,
              region: nil,
              deployment_id: nil,
              roles: [],
              state: "joining",
              self: false,
              via: ["dns"],
              first_seen_at: 1_765_299_990_000,
              error: "unreachable",
              monitor_id: nil,
              monitor_name: nil,
              railway_status: nil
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
    replicas = Monitors.own_replicas(input.org_id)
    items = rows(NodeInfo.all(), snap, System.system_time(:millisecond), replicas)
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
  # connected nodes with their published info, the strategy's peers that are not connected, then the running
  # replicas of Railway's instance list (`replicas`, `Monitors.own_replicas/1`) that no node answers for
  def rows(infos, snap, now, replicas \\ []) do
    peers = Map.new((snap && snap.peers) || [], &{&1.node, &1})
    connected = MapSet.new([node() | Node.list()])
    by_rid = Map.new(replicas, &{&1.replica_id, &1})

    clustered =
      for {n, info} <- infos, n in connected do
        p = peers[n] || %{}

        info
        |> Map.take([:replica_id, :region, :deployment_id, :roles, :hostname])
        |> Map.merge(%{
          node: to_string(n),
          address: n |> to_string() |> String.split("@") |> List.last(),
          state: "clustered",
          self: n == node(),
          via: Map.get(p, :via, []),
          first_seen_at: Map.get(p, :first_seen_at),
          error: nil
        })
        |> Map.merge(railway(by_rid[info[:replica_id]]))
      end

    found =
      for {n, p} <- peers, n not in connected do
        %{
          node: to_string(n),
          address: p.address,
          hostname: nil,
          replica_id: nil,
          region: nil,
          deployment_id: nil,
          roles: [],
          state: joining(now, p.first_seen_at),
          self: false,
          via: p.via,
          first_seen_at: p.first_seen_at,
          error: p.error
        }
        |> Map.merge(railway(nil))
      end

    answered = MapSet.new(clustered, & &1.replica_id)

    unanswered =
      for r <- replicas, r.replica_id not in answered, r.live do
        %{
          node: nil,
          address: nil,
          hostname: nil,
          replica_id: r.replica_id,
          region: r.region,
          deployment_id: r.deployment_id,
          roles: [],
          state: joining(now, r.first_seen_ms),
          self: false,
          via: ["railway"],
          first_seen_at: r.first_seen_ms,
          error: nil
        }
        |> Map.merge(railway(r))
      end

    Enum.sort_by(clustered ++ found ++ unanswered, &key/1)
  end

  defp joining(now, first_seen) when is_integer(first_seen) and now - first_seen < @joining_ms,
    do: "joining"

  defp joining(_now, _first_seen), do: "not_clustered"

  defp railway(nil), do: %{monitor_id: nil, monitor_name: nil, railway_status: nil}

  defp railway(r),
    do: %{monitor_id: r.monitor_id, monitor_name: r.monitor_name, railway_status: r.status}

  # nodes first by name, then node-less Railway replicas by id ("~" sorts after the node names)
  defp key(%{node: nil, replica_id: rid}), do: "~" <> rid
  defp key(%{node: n}), do: n

  defp page(items, limit, after_key) do
    rest = if after_key, do: Enum.drop_while(items, &(key(&1) <= after_key)), else: items
    {page, more} = Enum.split(rest, limit)
    {page, if(more != [] and page != [], do: key(List.last(page)))}
  end
end
