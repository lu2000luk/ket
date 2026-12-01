defmodule Ket.Ops.Scripts.ScratchSchemas do
  @moduledoc false
  # shared parts of the scripts.scratch_* Ops (03 §22)
  alias Ket.Scripts.Scratch
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @run "inv_01jdc5m2v0ewsr4r3ph1yt8q9k"

  def env, do: @env
  def run, do: @run

  def source,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: Scratch.max_source(),
      description:
        "the script body: top-level await and return (the result) work, static imports (npm via esm.sh) are hoisted"
    }

  def lang, do: %Schema{type: :string, enum: ["ts", "js"], default: "ts"}

  def event,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :integer, description: "1, 2, ... (SSE `id`, pass as `after`)"},
        event: %Schema{type: :string, enum: ["log", "call", "result", "error", "done"]},
        ts: %Schema{type: :integer, description: "Unix ms"},
        t_us: %Schema{
          type: :integer,
          description: "µs since the run started (a log line: when the script logged it)"
        },
        data: %Schema{type: :object, additionalProperties: true}
      }
    }

  def page,
    do: %{
      run_id: %Schema{type: :string},
      status: %Schema{
        type: :string,
        enum: ~w(running ok error timeout killed cancelled build_failed)
      },
      done: %Schema{type: :boolean},
      events: %Schema{type: :array, items: event()},
      next: %Schema{type: :integer, description: "the last event id returned"}
    }
end

defmodule Ket.Ops.Scripts.ScratchRun do
  @moduledoc "Op `scripts.scratch_run` (03 §22): run a script body once as the caller, without saving it."
  alias Ket.Ops.Scripts.{Schemas, ScratchSchemas}
  alias Ket.Scripts.Scratch
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsScratchRunInput",
        %{
          source: ScratchSchemas.source(),
          lang: ScratchSchemas.lang(),
          context: %Schema{
            type: :object,
            properties: %{
              kind: %Schema{type: :string, enum: Scratch.kinds()},
              id: %Schema{type: :string, minLength: 1, maxLength: 200}
            },
            required: [:kind, :id],
            additionalProperties: false,
            description: "the page entity, returned by utils.scratchpad.current()"
          },
          args: %Schema{description: "any JSON value, returned by utils.scratchpad.args()"},
          allow_writes: %Schema{type: :boolean, default: false},
          confirm: %Schema{
            type: :boolean,
            description: "required with allow_writes in production"
          },
          timeout_ms: %Schema{type: :integer, minimum: 100, maximum: 30_000, default: 10_000}
        },
        [:source]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsScratchRun",
      type: :object,
      properties: %{
        run_id: %Schema{type: :string, description: "`inv_` id of the run"},
        status: %Schema{type: :string, enum: ["running"]},
        read_only: %Schema{type: :boolean},
        capabilities: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the bridge capabilities of the run: the caller's permissions here"
        }
      }
    })
  end

  use Ket.Op,
    name: "scripts.scratch_run",
    summary: "Run a scratch script once",
    description: """
    Runs `source` once in this environment as the caller, without saving it (a scratchpad): no version, no
    deployment, only an audit row. Returns `run_id` at once; read the live events with scripts.scratch_stream
    (SSE on GET .../scratch_runs/:run_id/stream). The script can do what the caller may do here (`capabilities`).
    It is read-only unless `allow_writes`: every write then fails with forbidden_capability, details.reason
    scratch_read_only. In production, `allow_writes` needs `confirm: true`. Writes are audited as the caller with
    via scratchpad and the run id. `context` ({kind, id}: user, event, flag, cohort, insight, crash, session,
    dataset) is loaded by utils.scratchpad.current(); utils.scratchpad.user(id) etc. load others, `args` is
    utils.scratchpad.args(). Limits: timeout_ms (default 10000, at most 30000), 30 runs per minute
    and 3 at once per caller. Events are kept 10 minutes.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scratch_runs"},
    risk: :read,
    audit_read: true,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          env_id: ScratchSchemas.env(),
          source:
            "const u = await utils.scratchpad.user(\"usr_01jdc5m2v0ewsr4r3ph1yt8q9m\");\nreturn u.props;",
          context: %{kind: "user", id: "usr_01jdc5m2v0ewsr4r3ph1yt8q9m"}
        },
        output: %{
          run_id: ScratchSchemas.run(),
          status: "running",
          read_only: true,
          capabilities: ["events:read", "flags:read", "kv:read", "users:read"]
        },
        note: "a read-only run with the page user as context"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, out} <- Scratch.start(actor, opts[:target], Map.from_struct(input)) do
      {:ok, out,
       %{
         run_id: [nil, out.run_id],
         lang: [nil, input.lang || "ts"],
         allow_writes: [nil, input.allow_writes == true],
         context: [nil, input.context && Map.take(input.context, [:kind, :id])],
         source_sha256: [nil, Base.encode16(:crypto.hash(:sha256, input.source), case: :lower)],
         source_bytes: [nil, byte_size(input.source)]
       }}
    end
  end
end

defmodule Ket.Ops.Scripts.ScratchStream do
  @moduledoc """
  Op `scripts.scratch_stream` (03 §22): the events of a scratch run. As a call it answers the buffered events after
  `after`; `GET .../scratch_runs/:run_id/stream` with `accept: text/event-stream` streams them live
  (`KetWeb.ScratchStream`, which runs this Op with `opts[:subscribe]`).
  """
  alias Ket.Ops.Scripts.{Schemas, ScratchSchemas}
  alias Ket.Scripts.Scratch
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsScratchStreamInput",
        %{
          run_id: %Schema{type: :string, description: "`inv_` id from scripts.scratch_run"},
          after: %Schema{
            type: :integer,
            minimum: 0,
            default: 0,
            description: "last event id seen"
          },
          limit: %Schema{type: :integer, minimum: 1, maximum: 2_000, default: 500},
          wait_ms: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 30_000,
            default: 0,
            description: "wait up to this long for the run to finish before answering"
          }
        },
        [:run_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsScratchEvents",
      type: :object,
      properties: ScratchSchemas.page()
    })
  end

  use Ket.Op,
    name: "scripts.scratch_stream",
    summary: "Read a scratch run's events",
    description: """
    The events of a scratch run started by the caller, in order: log (console.* lines: level, message, attrs),
    call (each bridge op with op, redacted args, status and duration in µs), result (value, the returned JSON),
    error (name, message, stack; diagnostics for a build failure) and finally done (status ok, error, timeout,
    killed, cancelled or build_failed, wall_ms, build_ms, cpu_ms, bridge_calls). Pass the last `next` as `after` to
    poll for more until `done`, or pass `wait_ms` (≤ 30000) to wait for the run to finish first. GET on this route with accept: text/event-stream streams them live as SSE (event
    id = `id`, Last-Event-ID resumes). Runs are kept 10 minutes; another member's run is not_found.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scratch_runs/:run_id/stream"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: ScratchSchemas.env(), run_id: ScratchSchemas.run(), after: 0},
        output: %{
          run_id: ScratchSchemas.run(),
          status: "ok",
          done: true,
          events: [
            %{
              id: 1,
              event: "call",
              ts: 1_763_632_800_123,
              t_us: 1_240,
              data: %{
                op: "scratchpad.load",
                args: ~s({"id":"usr_1","kind":"user"}),
                status: "ok",
                us: 950
              }
            },
            %{
              id: 2,
              event: "log",
              ts: 1_763_632_800_124,
              t_us: 1_900,
              data: %{level: "info", message: "pro"}
            },
            %{
              id: 3,
              event: "result",
              ts: 1_763_632_800_125,
              t_us: 2_310,
              data: %{value: %{"plan" => "pro"}}
            },
            %{
              id: 4,
              event: "done",
              ts: 1_763_632_800_126,
              t_us: 41_000,
              data: %{status: "ok", wall_ms: 41, build_ms: 30, cpu_ms: nil, bridge_calls: 2}
            }
          ],
          next: 4
        },
        note: "a finished run"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env_id

    case opts[:subscribe] do
      true ->
        Scratch.subscribe(actor, env, input.run_id, input.after || 0)

      _ ->
        Scratch.wait(
          actor,
          env,
          input.run_id,
          input.after || 0,
          input.limit || 500,
          input.wait_ms || 0
        )
    end
  end
end

defmodule Ket.Ops.Scripts.ScratchCancel do
  @moduledoc "Op `scripts.scratch_cancel` (03 §22)."
  alias Ket.Ops.Scripts.{Schemas, ScratchSchemas}
  alias Ket.Scripts.Scratch
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsScratchCancelInput",
        %{run_id: %Schema{type: :string, description: "`inv_` id from scripts.scratch_run"}},
        [:run_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsScratchCancelled",
      type: :object,
      properties: Map.take(ScratchSchemas.page(), [:run_id, :status, :done])
    })
  end

  use Ket.Op,
    name: "scripts.scratch_cancel",
    summary: "Cancel a scratch run",
    description: """
    Cancels a running scratch run started by the caller: its bridge calls are refused from now on, a busy isolate is
    killed by the watchdog, and its last event is done with status cancelled. A finished run is left as it is.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scratch_runs/:run_id/cancel"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: ScratchSchemas.env(), run_id: ScratchSchemas.run()},
        output: %{run_id: ScratchSchemas.run(), status: "cancelled", done: true},
        note: "a run stopped mid-way"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, out} <- Scratch.cancel(actor, opts[:target].env_id, input.run_id) do
      {:ok, Map.take(out, [:run_id, :status, :done]), %{run_id: [nil, input.run_id]}}
    end
  end
end

defmodule Ket.Ops.Scripts.ScratchPromote do
  @moduledoc "Op `scripts.scratch_promote` (03 §22): save a scratch as a script draft."
  alias Ket.Ops.Scripts.{Schemas, ScratchSchemas, Script, Version}
  alias Ket.Scripts.{Build, Store}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsScratchPromoteInput",
        %{
          source: ScratchSchemas.source(),
          lang: ScratchSchemas.lang(),
          script_id: %Schema{
            type: :string,
            description: "add the draft as a new version of this script (`scr_` id or slug)"
          },
          slug: %Schema{type: :string, description: "a new script's slug (without script_id)"},
          name: %Schema{type: :string, maxLength: 200, description: "a new script's name"},
          message: %Schema{type: :string, maxLength: 500}
        },
        [:source]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsScratchPromoted",
      type: :object,
      properties: %{script: Script, version: Version}
    })
  end

  use Ket.Op,
    name: "scripts.scratch_promote",
    summary: "Save a scratch as a script draft",
    description: """
    Saves a scratch body as a script draft: a new script (`slug`, `name`) or a new version of `script_id`, built like
    any version and not deployed. The body becomes `export async function main()` in index.ts (index.js for js),
    imports hoisted, so the draft builds as is; register `main` as a hook (e.g. `schedules.cron(name, spec).run =
    main`) before deploying it. The dashboard opens the draft in the script editor.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scratch_runs/promote"},
    risk: :write,
    toolset: :scripts,
    resource_key: {:script, {__MODULE__, :key}},
    examples: [
      %{
        input: %{
          env_id: ScratchSchemas.env(),
          source: "return await users.get({ id: \"usr_1\" });",
          slug: "welcome-mail",
          name: "Welcome mail"
        },
        output: %{script: Schemas.script_example(), version: Schemas.version_example("building")},
        note: "a new script from the scratchpad"
      }
    ]

  @doc false
  # R-19: the script's slug, existing (script_id) or new (slug)
  def key(input, target),
    do: if(input.script_id, do: Schemas.slug(input, target), else: input.slug)

  @impl true
  def run(actor, input, opts) do
    project = opts[:target].project_id
    lang = input.lang || "ts"
    file = if lang == "js", do: "index.js", else: "index.ts"

    text =
      "// Saved from the scratchpad (03 §22). Register `main` as a hook before deploying, e.g.\n" <>
        ~s|// schedules.cron("nightly", "0 3 * * *").run = main;\n| <>
        Build.wrap_scratch(input.source, lang, :main)

    with {:ok, s} <- script(actor, project, input),
         {:ok, v} <-
           Store.create_version(
             s,
             %{files: %{file => text}, entry: file, message: input.message},
             actor.id
           ) do
      {:ok, %{script: Schemas.render_script(s), version: Schemas.render_version(v)},
       %{script_id: [nil, s.id], version_id: [nil, v.id], number: [nil, v.number]}}
    end
  end

  defp script(_actor, project, %{script_id: id}) when is_binary(id),
    do: Store.get_script(project, id)

  defp script(_actor, _project, %{slug: nil}),
    do: {:error, Ket.Error.new(:invalid_input, "give script_id or a slug for a new script")}

  defp script(actor, project, input) do
    Store.create_script(%{
      project_id: project,
      slug: input.slug,
      name: input.name || input.slug,
      created_by: actor.id,
      origin: if(Ket.Actor.model?(actor), do: "agent", else: "dashboard"),
      runtime: "js"
    })
  end
end
