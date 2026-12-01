defmodule Ket.Ops.ScriptHandlers.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  # plain maps: OpenApiSpex.schema/1 builds the struct
  def env_input(title, extra \\ %{}, required \\ []) do
    %{
      title: title,
      type: :object,
      properties:
        Map.merge(
          %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
          extra
        ),
      required: [:env_id | required],
      additionalProperties: false
    }
  end

  def object(title, description),
    do: %{title: title, type: :object, properties: %{}, description: description}
end

defmodule Ket.Ops.ScriptHandlers.List do
  @moduledoc "Op `script_handlers.list` (03 §6.3, §18): the environment's installed hook handlers."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.env_input("ScriptHandlersListInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.object(
        "ScriptHandlersListOutput",
        "{version, hooks: [{hook, family, variant, handlers: [{script, priority, stable, canary, ...}]}]}"
      )
    )
  end

  use Ket.Op,
    name: "script_handlers.list",
    summary: "List installed hook handlers",
    description: """
    The hook handlers installed in the environment, as the dispatcher runs them: per hook id (for example
    crash.report or http.route:GET /x/:id) its family, variant (sync or background) and handlers in run order, each
    with the script, priority, stable and canary targets (deployment, version key, capabilities), canary share in
    basis points, timeout, durable, fail mode, sampling, whether a `when` prefilter is set, the route or compute
    options, and for cached hooks their deps and cache_ttl_ms. `version` is the registry version; null when nothing is installed.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/handlers"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          version: 12,
          hooks: [
            %{
              hook: "crash.report",
              family: "event",
              variant: "background",
              handlers: [
                %{
                  script: "crash-alerts",
                  script_id: "scr_01h455vb4pex5vsknk084sn02q",
                  priority: 100,
                  canary_bp: 0,
                  timeout_ms: 5000,
                  durable: false,
                  fail_mode: "open",
                  sample: nil,
                  ttl_ms: nil,
                  auth: nil,
                  cors: nil,
                  rate_limit: nil,
                  stable: %{
                    deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
                    version_key: "v1",
                    scv_id: "scv_01h455vb4pex5vsknk084sn02q",
                    capabilities: ["crash.read"]
                  },
                  canary: nil,
                  prefilter: false
                }
              ]
            }
          ]
        },
        note: "every handler"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    {:ok, Dispatch.installed(opts[:target].env_id) || %{version: nil, hooks: []}}
  end
end

defmodule Ket.Ops.ScriptHandlers.Reload do
  @moduledoc "Op `script_handlers.reload` (03 §6.3): re-reads the environment's registry on every node."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.env_input("ScriptHandlersReloadInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.object("ScriptHandlersReloadOutput", "{version, hooks: count}"))
  end

  use Ket.Op,
    name: "script_handlers.reload",
    summary: "Reload the hook registry",
    description: """
    Re-reads the environment's compiled hook registry from the deployments store and installs it on every node
    (they keep the newer version). Use it after a node restart or when a node serves stale handlers; deploys do it
    themselves. Returns the installed version (the environment's config version; null when nothing is deployed)
    and number of hook ids.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/handlers/reload"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{version: 12, hooks: 1},
        note: "reload"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    with {:ok, r} <- Dispatch.reload(opts[:target].env_id),
         do: {:ok, r, %{version: [nil, r.version]}}
  end
end

defmodule Ket.Ops.ScriptHandlers.Stats do
  @moduledoc "Op `script_handlers.stats` (03 §14.2): per-hook invocation counts and p50 latency."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.env_input("ScriptHandlersStatsInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.object(
        "ScriptHandlersStatsOutput",
        "{hooks: {hook_id: {counts: {status: n}, cache: {hit, miss, bypass}, p50: {deployment_id: {p50_us, samples}}}}}"
      )
    )
  end

  use Ket.Op,
    name: "script_handlers.stats",
    summary: "Per-hook invocation metrics",
    description: """
    Invocation counts per hook id and status (ok, error, timeout, rejected, shed, circuit_open, killed, filtered,
    effect_rejected, invalid_result) since the scripts nodes started, summed over them, and the median duration
    per deployment that the dispatcher uses to reject calls whose remaining deadline is too short, and for hooks
    declared with deps the hook output cache lookups (hit, miss, bypass; hit rate = hit / (hit + miss)). Take two
    reads for a rate.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/handlers/stats"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          hooks: %{
            "crash.report" => %{
              counts: %{"ok" => 120, "error" => 2},
              cache: %{},
              p50: %{"dpl_01h455vb4pex5vsknk084sn02q" => %{p50_us: 850, samples: 122}}
            },
            "ai.onRequest.initialPickModel" => %{
              counts: %{"ok" => 1040},
              cache: %{"hit" => 1000, "miss" => 40},
              p50: %{"dpl_01h455vb4pex5vsknk084sn02q" => %{p50_us: 3100, samples: 40}}
            }
          }
        },
        note: "metrics"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{hooks: Dispatch.stats(opts[:target].env_id)}}
end

defmodule Ket.Ops.ScriptBreakers.List do
  @moduledoc "Op `script_breakers.list` (03 §6.2 rule 5): circuit breaker states of the environment's handlers."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.env_input("ScriptBreakersListInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.object(
        "ScriptBreakersListOutput",
        "{breakers: [{deployment_id, hook, nodes: {node: {state, consecutive_failures, open_for_ms, window_calls, window_failures}}}]}"
      )
    )
  end

  use Ket.Op,
    name: "script_breakers.list",
    summary: "List circuit breakers",
    description: """
    The circuit breaker of every (deployment, hook) pair installed in the environment, per scripts node: state
    (closed, open, half_open), consecutive failures, milliseconds until an open breaker lets a probe through, and
    the calls and failures of the current 10 s window. A breaker opens for 30 s after 5 consecutive failures or
    more than 50 % failures over at least 20 calls in 10 s; while open the hook's fail mode applies.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/breakers"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          breakers: [
            %{
              deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
              hook: "crash.report",
              nodes: %{
                "ket@node1" => %{
                  state: "closed",
                  consecutive_failures: 0,
                  open_for_ms: nil,
                  window_calls: 20,
                  window_failures: 0
                }
              }
            }
          ]
        },
        note: "every breaker"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{breakers: Dispatch.breakers(opts[:target].env_id)}}
end

defmodule Ket.Ops.ScriptBreakers.Reset do
  @moduledoc "Op `script_breakers.reset`: closes one breaker on every scripts node."
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Scripts.Dispatch
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptBreakersResetInput",
        %{
          deployment_id: %Schema{type: :string, description: "`dpl_` deployment of the handler"},
          hook: %Schema{type: :string, description: "hook id, e.g. crash.report"}
        },
        [:deployment_id, :hook]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.object("ScriptBreakersResetOutput", "{deployment_id, hook, nodes}")
    )
  end

  use Ket.Op,
    name: "script_breakers.reset",
    summary: "Reset a circuit breaker",
    description: """
    Closes the circuit breaker of one handler (deployment and hook id, as script_breakers.list shows them) on
    every scripts node, so the next call runs instead of waiting for the half-open probe. Use it after fixing what
    the script depended on. A pair not installed in this environment is not_found.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/breakers/reset"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
          hook: "crash.report"
        },
        output: %{
          deployment_id: "dpl_01h455vb4pex5vsknk084sn02q",
          hook: "crash.report",
          nodes: ["ket@node1"]
        },
        note: "close one breaker"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <-
           Dispatch.reset_breaker(
             opts[:target].env_id,
             input.deployment_id,
             input.hook
           ),
         do: {:ok, r, %{deployment_id: [nil, input.deployment_id], hook: [nil, input.hook]}}
  end
end
