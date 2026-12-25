defmodule Ket.Ops.ScriptObs.Schemas do
  @moduledoc false
  alias Ket.Scripts.Observe.{Redact, Writer}
  alias OpenApiSpex.Schema

  @statuses ~w(ok error timeout rejected shed circuit_open killed filtered effect_rejected)

  def statuses, do: @statuses

  def invocation do
    %Schema{
      type: :object,
      description:
        "one script_invocations row: inv_id, ts, script_id, version_id, deployment_id, hook, hook_class, " <>
          "runtime, trigger_id, user_id, status, error {name, message, frame} | null, wall_us, queue_us, cpu_us, " <>
          "bridge_calls, bridge_us, effects (filtered rows: the count), attempt, cold, node, proc, log_lines, " <>
          "ctx_ref (captured ctx), request_id, cache (hit | miss | bypass for hooks with deps, else null) and " <>
          "external_ref (runtime external: the workflow tool's id of its run, else null)",
      properties: %{
        inv_id: %Schema{type: :string},
        ts: %Schema{type: :string, format: :"date-time"},
        script_id: %Schema{type: :string, nullable: true},
        version_id: %Schema{type: :string, nullable: true},
        deployment_id: %Schema{type: :string, nullable: true},
        hook: %Schema{type: :string},
        hook_class: %Schema{type: :string, enum: ~w(sync background durable)},
        status: %Schema{type: :string, enum: @statuses},
        error: %Schema{type: :object, nullable: true},
        wall_us: %Schema{type: :integer},
        ctx_ref: %Schema{type: :string, nullable: true},
        cache: %Schema{type: :string, nullable: true, description: "hit, miss or bypass"},
        runtime: %Schema{
          type: :string,
          enum: ~w(js elixir external),
          description: "external: a workflow tool ran it"
        },
        external_ref: %Schema{
          type: :string,
          nullable: true,
          description: "the workflow tool's id of its run"
        }
      }
    }
  end

  def log_line do
    %Schema{
      type: :object,
      description:
        "ts, inv_id, script_id, version_id, seq, level (debug|info|warn|error), message, attrs (JSON or null; " <>
          "the `bridge spans` debug line holds attrs.spans [{op, start_offset_us, dur_us, status}])",
      properties: %{
        ts: %Schema{type: :string, format: :"date-time"},
        inv_id: %Schema{type: :string, nullable: true},
        seq: %Schema{type: :integer},
        level: %Schema{type: :string, enum: ~w(debug info warn error)},
        message: %Schema{type: :string}
      }
    }
  end

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  def opts(opts), do: Keyword.take(opts, [:conn, :database])

  @doc false
  # PII-tagged values masked for callers without pii:read (OD-26)
  def pii_keys(actor, target) do
    if Ket.Authz.can?(actor, "pii:read", target),
      do: MapSet.new(),
      else: Writer.pii_keys(target.project_id)
  end

  def mask_logs(logs, keys),
    do: Enum.map(logs, &%{&1 | attrs: Redact.mask_pii(&1.attrs, keys)})
end

defmodule Ket.Ops.ScriptInvocations.List do
  @moduledoc "Op `script_invocations.list` (03 §14.1, §18): the environment's script invocations."
  alias Ket.Ops.ScriptObs.Schemas
  alias Ket.Scripts.Observe.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptInvocationsListInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        script_id: %Schema{type: :string, maxLength: 64, description: "`scr_` id"},
        version_id: %Schema{type: :string, maxLength: 64, description: "`scv_` id"},
        deployment_id: %Schema{type: :string, maxLength: 64, description: "`dpl_` id"},
        hook: %Schema{type: :string, maxLength: 300, description: "exact hook id"},
        q: %Schema{
          type: :string,
          maxLength: 200,
          description:
            "text in the hook, error name or message (any case), or the exact trigger id"
        },
        min_wall_us: %Schema{
          type: :integer,
          minimum: 0,
          description: "only invocations that took at least this long (wall time, µs)"
        },
        status: %Schema{
          type: :array,
          items: %Schema{type: :string, enum: Schemas.statuses()},
          maxItems: 9
        },
        trigger_id: %Schema{
          type: :string,
          maxLength: 256,
          description: "what fired it (event uuid, job id, ...)"
        },
        user_id: %Schema{type: :string, maxLength: 64, description: "`usr_` id"},
        captured: %Schema{
          type: :boolean,
          description: "only invocations with a captured ctx (replayable)"
        },
        from: %Schema{type: :string, format: :"date-time", description: "ts >= from"},
        to: %Schema{type: :string, format: :"date-time", description: "ts < to"},
        limit: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 50"},
        after: %Schema{type: :string, maxLength: 200, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptInvocationsListOutput",
      type: :object,
      properties: %{
        invocations: %Schema{type: :array, items: Schemas.invocation()},
        next: %Schema{type: :string, nullable: true, description: "cursor of the next page"}
      },
      required: [:invocations]
    })
  end

  use Ket.Op,
    name: "script_invocations.list",
    summary: "List script invocations",
    description: """
    Lists the environment's script handler invocations, newest first (default 50, at most 200 per page; pass `next`
    as `after`). Filters: script_id, version_id, deployment_id, hook, status (ok, error, timeout, rejected, shed,
    circuit_open, killed, filtered, effect_rejected), trigger_id, user_id, captured (only replayable ones), q (text
    in the hook or error, or the exact trigger id), min_wall_us (slow ones), from/to.
    Each row has the timing (wall_us, cpu_us, bridge_us), bridge call and effect counts, the error name, message
    and top frame, whether it was a cold load, the node and process, and ctx_ref when its ctx was captured for
    replay with scripts.test. Filtered (prefilter false) invocations are one row per minute with the count in
    effects. Rows are kept 30 days.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/invocations"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: ["error"], limit: 1},
        output: %{
          invocations: [
            %{
              inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k",
              ts: "2026-11-20T10:00:00.123Z",
              script_id: "scr_01jdc5m2v0ewsr4r3ph1yt8q9m",
              version_id: "scv_01jdc5m2v0ewsr4r3ph1yt8q9n",
              deployment_id: "dpl_01jdc5m2v0ewsr4r3ph1yt8q9p",
              hook: "crash.report",
              hook_class: "sync",
              status: "error",
              error: %{
                name: "TypeError",
                message: "x is undefined",
                frame: "at handler (main.js:3:9)"
              },
              wall_us: 1840,
              ctx_ref: "org_x/prj_y/env_z/script-ctx/2026/11/inv_01jdc5m2v0ewsr4r3ph1yt8q9k.json"
            }
          ],
          next: nil
        },
        note: "the latest failure"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters =
      Map.take(
        Ket.Op.params(input),
        ~w(script_id version_id deployment_id hook q min_wall_us status trigger_id user_id captured from to limit after)a
      )

    Read.invocations(opts[:target].env_id, filters, Schemas.opts(opts))
  end
end

defmodule Ket.Ops.ScriptInvocations.Get do
  @moduledoc "Op `script_invocations.get` (03 §14, §18): one invocation with its logs, spans and captured ctx."
  alias Ket.Ops.ScriptObs.Schemas
  alias Ket.Scripts.Observe
  alias Ket.Scripts.Observe.{Read, Redact}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptInvocationsGetInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        inv_id: %Schema{type: :string, maxLength: 64, description: "`inv_` id"}
      },
      required: [:env_id, :inv_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptInvocationsGetOutput",
      type: :object,
      properties: %{
        invocation: Schemas.invocation(),
        logs: %Schema{type: :array, items: Schemas.log_line()},
        spans: %Schema{type: :array, items: %Schema{type: :object}},
        capture: %Schema{
          type: :object,
          nullable: true,
          description:
            "{ctx, output {status, result, effects, error}, version_key, capabilities, pii_masked}"
        }
      },
      required: [:invocation, :logs, :spans]
    })
  end

  use Ket.Op,
    name: "script_invocations.get",
    summary: "Get a script invocation",
    description: """
    One script invocation by its inv_ id: the script_invocations row, its log lines in order (script logs and late
    lines from floating calls), the bridge spans (op, start_offset_us, dur_us, status) for a waterfall and, when
    the ctx was captured (always for failures, a sample of ok invocations outside production), the capture: the
    exact ctx, what the version returned (status, result, effects, error), the version key and capabilities.
    Replay it with scripts.test from: {inv_id}. PII-tagged values are masked for callers without pii:read.
    Captures are kept 7 days, logs 7 days, rows 30 days.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/invocations/:inv_id"},
    risk: :read,
    toolset: :scripts,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k"
        },
        output: %{
          invocation: %{
            inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k",
            ts: "2026-11-20T10:00:00.123Z",
            hook: "crash.report",
            hook_class: "sync",
            status: "ok",
            error: nil,
            wall_us: 950,
            ctx_ref: nil,
            cache: "miss"
          },
          logs: [
            %{
              ts: "2026-11-20T10:00:00.124Z",
              inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k",
              seq: 0,
              level: "info",
              message: "seen"
            }
          ],
          spans: [%{op: "user.kv.get", start_offset_us: 120, dur_us: 310, status: "ok"}],
          capture: nil
        },
        note: "an ok invocation without a capture"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    o = Schemas.opts(opts)

    with {:ok, row} <- Read.invocation(target.env_id, input.inv_id, o),
         {:ok, %{logs: logs}} <- Read.logs(target.env_id, %{inv_id: input.inv_id, limit: 600}, o) do
      keys = Schemas.pii_keys(actor, target)
      {spans, lines} = Enum.split_with(logs, &(&1.message == "bridge spans"))

      {:ok,
       %{
         invocation: row,
         logs: Schemas.mask_logs(lines, keys),
         spans: Enum.flat_map(spans, &List.wrap(get_in(&1, [:attrs, "spans"]))),
         capture: capture(row, keys)
       }}
    end
  end

  defp capture(%{ctx_ref: nil}, _keys), do: nil

  defp capture(%{ctx_ref: ref, ts: ts}, keys) do
    # the 7-day capture lifecycle (03 §14.3): an older snapshot the pruner missed is not served
    with true <- DateTime.diff(DateTime.utc_now(), ts, :day) < 7,
         {:ok, snap} <- Observe.load_capture(ref) do
      %{
        ctx: Redact.mask_pii(snap["ctx"], keys),
        output: Redact.mask_pii(snap["output"], keys),
        version_key: snap["version_key"],
        capabilities: snap["capabilities"],
        pii_masked: snap["pii_masked"] == true or MapSet.size(keys) > 0
      }
    else
      _ -> nil
    end
  end
end

defmodule Ket.Ops.ScriptLogs.Query do
  @moduledoc "Op `script_logs.query` (03 §14.1, §18): search the environment's script log lines."
  alias Ket.Ops.ScriptObs.Schemas
  alias Ket.Scripts.Observe.Read
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptLogsQueryInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        script_id: %Schema{type: :string, maxLength: 64, description: "`scr_` id"},
        version_id: %Schema{type: :string, maxLength: 64, description: "`scv_` id"},
        inv_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "one invocation's lines, in order"
        },
        level: %Schema{
          type: :string,
          enum: ~w(debug info warn error),
          description: "minimum level"
        },
        q: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description: "case-insensitive substring"
        },
        spans: %Schema{type: :boolean, description: "false: leave out the `bridge spans` lines"},
        from: %Schema{type: :string, format: :"date-time"},
        to: %Schema{type: :string, format: :"date-time"},
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 600,
          description: "default 100; >200 only with inv_id"
        },
        after: %Schema{type: :string, maxLength: 200}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptLogsQueryOutput",
      type: :object,
      properties: %{
        logs: %Schema{type: :array, items: Schemas.log_line()},
        next: %Schema{type: :string, nullable: true}
      },
      required: [:logs]
    })
  end

  use Ket.Op,
    name: "script_logs.query",
    summary: "Search script logs",
    description: """
    Searches the environment's script log lines (ctx.log.* and console output, kept 7 days), newest first (with
    inv_id: that invocation's lines in order). Filters: script_id, version_id, inv_id, level (minimum: debug, info,
    warn, error), q (case-insensitive substring of the message), from/to; spans: false leaves out the per-invocation
    `bridge spans` debug lines. Default 100 lines, at most 200 per page (600 for one invocation); pass `next` as
    `after`. Secret-looking values were redacted before storage; PII-tagged attrs are masked without pii:read.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/logs"},
    risk: :read,
    toolset: :scripts,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", level: "warn", q: "quota"},
        output: %{
          logs: [
            %{
              ts: "2026-11-20T10:00:00.124Z",
              inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k",
              seq: 2,
              level: "warn",
              message: "quota almost used"
            }
          ],
          next: nil
        },
        note: "warnings mentioning quota"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    filters =
      Map.take(
        Ket.Op.params(input),
        ~w(script_id version_id inv_id level q spans from to limit after)a
      )

    with {:ok, page} <- Read.logs(target.env_id, filters, Schemas.opts(opts)),
         do: {:ok, %{page | logs: Schemas.mask_logs(page.logs, Schemas.pii_keys(actor, target))}}
  end
end

defmodule Ket.Ops.Scripts.Test do
  @moduledoc "Op `scripts.test` (03 §14.4, §18): run a script version against a fixture or replay an invocation."
  alias Ket.Scripts.Replay
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptsTestInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        hook: %Schema{
          type: :string,
          maxLength: 300,
          description:
            "hook id; default: the replayed invocation's, or events.trigger:<name> for an event"
        },
        version_key: %Schema{
          type: :string,
          maxLength: 128,
          description: "scv_<id>:<sha12>:<env8>"
        },
        version_id: %Schema{
          type: :string,
          maxLength: 64,
          description:
            "an `scv_` deployed in this env (an external script's: any ready version of the project)"
        },
        source: %Schema{
          type: :string,
          maxLength: 1_048_576,
          description: "needs the build pipeline (#52)"
        },
        script: %Schema{
          type: :string,
          maxLength: 64,
          description: "the deployed handler of this script slug"
        },
        canary: %Schema{
          type: :boolean,
          description: "test the deployment's canary instead of stable"
        },
        fixture: %Schema{type: :object, description: "the ctx snapshot to invoke with"},
        from: %Schema{
          type: :object,
          properties: %{
            inv_id: %Schema{
              type: :string,
              maxLength: 64,
              description: "replay this captured invocation (exact)"
            },
            event_id: %Schema{
              type: :string,
              maxLength: 64,
              description: "rebuild the ctx from this event"
            }
          },
          additionalProperties: false
        },
        bridge: %Schema{type: :string, enum: ["mock", "live_read"]},
        mocks: %Schema{
          type: :object,
          description:
            "mock mode answers: kv {key: value}, connectors {name: rows}, fetch [{url prefix, method?, " <>
              "status?, headers?, body?}], ops {op: data}"
        },
        deadline_ms: %Schema{type: :integer, minimum: 1, maximum: 30_000},
        test_url: %Schema{
          type: :boolean,
          description:
            "external scripts on n8n: call /webhook-test/<path> (Listen for test event)"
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
      title: "ScriptsTestOutput",
      type: :object,
      properties: %{
        inv_id: %Schema{type: :string},
        hook: %Schema{type: :string},
        version_key: %Schema{type: :string},
        status: %Schema{type: :string},
        result: %Schema{nullable: true},
        effects: %Schema{type: :array, items: %Schema{type: :object}},
        would_do: %Schema{type: :array, items: %Schema{type: :object}},
        logs: %Schema{type: :array, items: %Schema{type: :object}},
        spans: %Schema{type: :array, items: %Schema{type: :object}},
        error: %Schema{type: :object, nullable: true},
        wall_us: %Schema{type: :integer},
        response: %Schema{
          type: :object,
          description:
            "external scripts: {url, status, headers, body, external_ref, request_bytes} of the tool's answer"
        },
        original: %Schema{type: :object, nullable: true},
        matches: %Schema{type: :object, nullable: true}
      },
      required: [:inv_id, :status, :effects, :would_do, :logs]
    })
  end

  use Ket.Op,
    name: "scripts.test",
    summary: "Test or replay a script",
    description: """
    Runs one invocation of a script version as a dry run on the sandbox pool: writes (kv.set, kv.incr,
    events.trigger, net.fetch, ...) never happen and come back in would_do ({key, from, to}, {name, props},
    {method, url, body_preview}); reads answer from mocks (bridge: mock, default with a fixture) or real data
    (live_read, default with from). The ctx is a fixture, from.inv_id (the captured ctx of a past invocation:
    exact, compared with what it returned in original/matches) or from.event_id (rebuilt from the stored event and
    the user as of now). The version is version_key, version_id, the replayed one, or the deployed handler of hook
    (script, canary). Returns status, result, effects, would_do, logs, spans, error and wall_us. An external
    script is really sent to its tool (header ket-test: 1) and response holds the answer; a model needs approval.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/test"},
    risk: :read,
    toolset: :scripts,
    core: true,
    dry_run: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          from: %{inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k"}
        },
        output: %{
          inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9q",
          hook: "crash.report",
          version_key: "scv_01jdc5m2v0ewsr4r3ph1yt8q9n:3fa9c0d2e1b4:9c1e22ab",
          status: "ok",
          result: %{priority: 5},
          effects: [%{t: "crash.set_priority", v: 5}],
          would_do: [%{op: "kv.set", key: "seen", from: nil, to: true}],
          logs: [],
          spans: [],
          error: nil,
          wall_us: 2100,
          original: %{
            status: "ok",
            result: %{priority: 5},
            effects: [%{t: "crash.set_priority", v: 5}]
          },
          matches: %{status: true, result: true, effects: true, reproduced: true}
        },
        note: "replay a captured invocation"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Ket.Op.params(input)
    from = params[:from] && Map.reject(Map.new(params.from), fn {_, v} -> is_nil(v) end)

    params =
      params
      |> Map.put(:from, if(from in [nil, %{}], do: nil, else: from))
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      # internal to `scripts.test_cases`, never from the caller
      |> Map.drop([:capabilities, :live_read_undeployed])
      |> Map.put(
        :mask_pii,
        Ket.Actor.model?(actor) or not Ket.Authz.can?(actor, "pii:read", target)
      )
      # not a dry run (12 §5.3): a model's call waits for a member
      |> Map.put(
        :send_external,
        not Ket.Actor.model?(actor) or match?(%{op: "scripts.test"}, opts[:proposal])
      )

    Replay.run(target, params, Keyword.take(opts, [:conn, :database]))
  end
end

defmodule Ket.Ops.ScriptSettings.Get do
  @moduledoc "Op `script_settings.get` (03 §14.3): an environment's script observability settings."
  alias Ket.Scripts.Observe.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptSettingsGetInput",
      type: :object,
      properties: %{env_id: Schemas.env()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptSettings",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        capture_ok_rate: %Schema{
          type: :number,
          description:
            "share of ok invocations whose ctx is captured (default 0.01, production 0)"
        }
      },
      required: [:env_id, :capture_ok_rate]
    })
  end

  use Ket.Op,
    name: "script_settings.get",
    summary: "Read an environment's script capture settings",
    description: """
    Reads the environment's script observability settings: capture_ok_rate, the share of ok invocations whose ctx
    is captured for replay (default 0.01 outside production, 0 in production). Failed, timed-out and killed
    invocations are always captured.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/settings"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{env_id: "env_01h455vb4pex5vsknk084sn02q", capture_ok_rate: 0.01},
        note: "a development environment"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, view(opts[:target].env)}

  @doc false
  def view(env),
    do: %{env_id: env.id, capture_ok_rate: Settings.effective(env)["capture_ok_rate"]}
end

defmodule Ket.Ops.ScriptSettings.Update do
  @moduledoc "Op `script_settings.update` (03 §14.3): change an environment's script capture rate."
  alias Ket.Ops.ScriptSettings.Get
  alias Ket.Scripts.Observe.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ScriptObs.Schemas

    OpenApiSpex.schema(%{
      title: "ScriptSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        capture_ok_rate: %Schema{
          type: :number,
          minimum: 0,
          maximum: 1,
          nullable: true,
          description: "null: the default"
        }
      },
      required: [:env_id, :capture_ok_rate],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "script_settings.update",
    summary: "Change an environment's script capture rate",
    description: """
    Sets capture_ok_rate (0..1), the share of ok script invocations whose ctx is captured for replay with
    scripts.test; null restores the default (0.01 outside production, 0 in production). Failures are always
    captured. Captured ctx is masked for PII-tagged properties unless the script holds the pii grant, and kept
    7 days. Scripts nodes apply the change within 30 s.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Get.Output,
    http: {:patch, "/api/v1/environments/:env_id/scripts/settings"},
    risk: :write,
    toolset: :scripts,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", capture_ok_rate: 0.1},
        output: %{env_id: "env_01h455vb4pex5vsknk084sn02q", capture_ok_rate: 0.1},
        note: "capture 10 % of ok invocations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Settings.effective(env)
    stored = (env.settings || %{})["scripts"] || %{}

    new =
      if input.capture_ok_rate == nil,
        do: Map.delete(stored, "capture_ok_rate"),
        else: Map.put(stored, "capture_ok_rate", input.capture_ok_rate)

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "scripts", new)
           }) do
      Settings.changed(env.id)
      view = Get.view(env)
      {:ok, view, %{capture_ok_rate: [old["capture_ok_rate"], view.capture_ok_rate]}}
    end
  end
end
