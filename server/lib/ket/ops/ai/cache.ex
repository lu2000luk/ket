defmodule Ket.Ops.AI.Cache.Stats do
  @moduledoc "Op `ai_cache.stats` (04 §8.7, §18.1)."
  alias Ket.AI.Cache
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCacheStatsInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule NodeStats do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCacheNodeStats",
      type: :object,
      properties: %{
        node: %Schema{type: :string},
        entries: %Schema{type: :integer},
        bytes: %Schema{type: :integer},
        hits: %Schema{type: :integer},
        misses: %Schema{type: :integer},
        writes: %Schema{type: :integer},
        bypasses: %Schema{type: :integer},
        semantic_hits: %Schema{type: :integer},
        semantic_misses: %Schema{type: :integer},
        semantic_writes: %Schema{type: :integer}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCacheStatsOutput",
      type: :object,
      properties: %{
        nodes: %Schema{type: :array, items: NodeStats},
        entries: %Schema{type: :integer},
        bytes: %Schema{type: :integer},
        hits: %Schema{type: :integer},
        misses: %Schema{type: :integer},
        hit_rate: %Schema{type: :number, nullable: true, description: "hits / (hits + misses)"},
        semantic_hits: %Schema{type: :integer},
        semantic_misses: %Schema{type: :integer},
        semantic_hit_rate: %Schema{
          type: :number,
          nullable: true,
          description: "semantic_hits / (semantic_hits + semantic_misses)"
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_cache.stats",
    summary: "Show AI response cache statistics",
    description: """
    The exact-match AI response cache of this environment (opt in per request with the ket-cache header: on,
    on;ttl=<seconds>, refresh): entries and bytes held per node, and lookup counters since each node started (hits,
    misses, writes, bypasses for n > 1 or refresh), plus the semantic cache's counters (aliases with
    response_cache.semantic: hits at or above the similarity threshold, misses, stored responses). hit_rate is hits /
    (hits + misses) over all nodes. Entries are keyed by provider and upstream model after routing, so an alias
    remap starts a fresh cache.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/cache/stats"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          nodes: [
            %{
              node: "ket@10.0.0.1",
              entries: 12,
              bytes: 48_000,
              hits: 30,
              misses: 10,
              writes: 10,
              bypasses: 0,
              semantic_hits: 3,
              semantic_misses: 7,
              semantic_writes: 7
            }
          ],
          entries: 12,
          bytes: 48_000,
          hits: 30,
          misses: 10,
          hit_rate: 0.75,
          semantic_hits: 3,
          semantic_misses: 7,
          semantic_hit_rate: 0.3
        },
        note: "cache statistics of an environment"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    nodes = Cache.cluster_stats(opts[:target].env_id)
    sum = fn k -> nodes |> Enum.map(&Map.fetch!(&1, k)) |> Enum.sum() end
    {h, m} = {sum.(:hits), sum.(:misses)}
    {sh, sm} = {sum.(:semantic_hits), sum.(:semantic_misses)}

    {:ok,
     %{
       nodes: nodes,
       entries: sum.(:entries),
       bytes: sum.(:bytes),
       hits: h,
       misses: m,
       hit_rate: if(h + m > 0, do: h / (h + m)),
       semantic_hits: sh,
       semantic_misses: sm,
       semantic_hit_rate: if(sh + sm > 0, do: sh / (sh + sm))
     }}
  end
end

defmodule Ket.Ops.AI.Cache.Purge do
  @moduledoc "Op `ai_cache.purge` (04 §8.7, §18.1)."
  alias Ket.AI.{Cache, SemanticCache}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCachePurgeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        model: %Schema{
          type: :string,
          maxLength: 512,
          description:
            "only entries of requests that named this model (alias, prompt or <provider>/<model>)"
        },
        key_prefix: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 64,
          pattern: "^[0-9a-f]+$",
          description: "only entries whose cache key (hex sha256) starts with this"
        },
        semantic: %Schema{
          type: :boolean,
          description:
            "also delete the semantic cache's stored responses (default true; not with key_prefix)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCachePurgeOutput",
      type: :object,
      properties: %{
        purged: %Schema{
          type: :integer,
          description:
            "entries dropped on this node and in the shared L2; other nodes drop theirs too"
        },
        semantic_purged: %Schema{
          type: :boolean,
          description:
            "whether the semantic cache's rows were deleted (false when ClickHouse failed)"
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_cache.purge",
    summary: "Purge the AI response cache",
    description: """
    Drops cached AI responses of this environment: all of them, those of requests that named one model (an alias,
    a ket/prompt reference or <provider>/<model>), or those whose cache key starts with key_prefix. Every node drops
    its entries and the optional Valkey L2 is cleared too; unless semantic is false or key_prefix is given, the
    semantic cache's stored responses (ClickHouse) of the same scope are deleted as well. The next matching request
    goes to the provider again.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/cache/purge"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", model: "oai/gpt-5-mini"},
        output: %{purged: 4, semantic_purged: true},
        note: "purge one model's cached responses"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    purged = Cache.purge(env_id, input.model, input.key_prefix)

    semantic =
      Map.get(input, :semantic) != false and input.key_prefix == nil and
        SemanticCache.purge(env_id, input.model) == :ok

    {:ok, %{purged: purged, semantic_purged: semantic}}
  end
end
