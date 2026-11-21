defmodule Ket.Ops.Insights.CacheStats do
  @moduledoc "Op `insights.cache_stats` (02 §10.8): the environment's result cache on every node."

  alias Ket.Insights.Cache
  alias Ket.Ops.Insights.Handle
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsCacheInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsCacheStatsOutput",
      type: :object,
      properties: %{
        nodes: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{node, entries, bytes, hits, misses, refreshes, hot}] per node"
        },
        cleared: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "insights.cache_stats",
    summary: "Inspect an environment's query cache",
    description: """
    Returns, per server node, the environment's cached query results (entries and bytes, insights and SQL alike),
    the lookups since the node started (hits, misses, refreshes) and how many slow insights are refreshed in the
    background. The cache is per node; insights.cache_clear empties it on every node.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/query_cache"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          nodes: [
            %{
              node: "ket@node1",
              entries: 14,
              bytes: 262_144,
              hits: 120,
              misses: 31,
              refreshes: 4,
              hot: 2
            }
          ]
        },
        note: "cache stats"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{nodes: Cache.cluster_stats(Handle.env(opts))}}
end

defmodule Ket.Ops.Insights.CacheClear do
  @moduledoc "Op `insights.cache_clear` (02 §10.8): drops the environment's cached results on every node."

  alias Ket.Insights.Cache
  alias Ket.Ops.Insights.{CacheStats, Handle}

  use Ket.Op,
    name: "insights.cache_clear",
    summary: "Clear an environment's query cache",
    description: """
    Drops every cached insight and SQL result of the environment, and its background refreshes, on every server
    node, so the next queries recompute from ClickHouse. Other environments are untouched.
    """,
    permission: "insights:write",
    scope: :environment,
    input: CacheStats.Input,
    output: CacheStats.Output,
    http: {:delete, "/api/v1/environments/:env_id/query_cache"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{cleared: true},
        note: "recompute everything"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    :ok = Cache.clear(Handle.env(opts))
    {:ok, %{cleared: true}, %{cleared: [nil, true]}}
  end
end
