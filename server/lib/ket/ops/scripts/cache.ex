defmodule Ket.Ops.ScriptCache.Clear do
  @moduledoc "Op `script_cache.clear` (03 §6.4, R-27): drops hook output cache entries on every scripts node."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch.Cache
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input("ScriptCacheClearInput", %{
        script_id: %Schema{
          type: :string,
          description:
            "`scr_` script whose entries to drop; all of the environment's when omitted"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptCacheClearOutput",
      type: :object,
      properties: %{
        cleared: %Schema{
          type: :integer,
          description: "entries dropped, summed over the scripts nodes"
        }
      },
      required: [:cleared]
    })
  end

  use Ket.Op,
    name: "script_cache.clear",
    summary: "Clear the hook output cache",
    description: """
    Drops the cached results of hooks declared with deps (hook({deps: [...]})) in the environment, on every
    scripts node: all of them, or only those of script_id. The next call of each such hook runs the script again
    and caches its new result. A redeploy never needs this (the cache key holds the script version); use it when a
    handler reads something its deps do not name (time, net.fetch bodies, config without "config") and the cached
    results must not wait for their TTL.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/cache/clear"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{cleared: 12},
        note: "every cached result of the environment"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          script_id: "scr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{cleared: 3},
        note: "one script's"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    script = Map.get(input, :script_id)

    with :ok <- script_id(script) do
      n = Cache.clear(opts[:target].env_id, script)
      {:ok, %{cleared: n}, %{script_id: [nil, script], cleared: [nil, n]}}
    end
  end

  defp script_id(nil), do: :ok

  defp script_id(id) do
    case Ket.ID.decode(id, "scr") do
      {:ok, _} -> :ok
      _ -> {:error, Ket.Error.new(:invalid_input, "script_id must be a scr_ id")}
    end
  end
end
