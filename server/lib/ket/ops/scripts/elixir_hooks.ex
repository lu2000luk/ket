defmodule Ket.Ops.ElixirHooks.Schemas do
  @moduledoc false
  # shared schemas of the elixir_hooks.* Ops (03 §13)
  require OpenApiSpex
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  @fields ~w(id project_id slug number status elixir_module bundle_sha256 bundle_bytes source_sha256 manifest
             diagnostics message loaded created_by)a

  OpenApiSpex.schema(%{
    title: "ElixirHookVersion",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`scv_` id; also the version's load key"},
      project_id: %Schema{type: :string},
      slug: %Schema{type: :string, description: "the script's slug"},
      number: %Schema{type: :integer, description: "1, 2, 3… per slug"},
      status: %Schema{type: :string, enum: ["ready", "failed"]},
      elixir_module: %Schema{
        type: :string,
        nullable: true,
        description:
          "generated namespace, e.g. Elixir.KetHooks.V3f2a…; the entry module is <namespace>.Hooks"
      },
      bundle_sha256: %Schema{type: :string, nullable: true},
      bundle_bytes: %Schema{type: :integer, nullable: true},
      source_sha256: %Schema{type: :string},
      manifest: %Schema{
        type: :object,
        description: "{hooks: [{id, options}], ext_functions: [name], capabilities: [permission]}"
      },
      diagnostics: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          description: "{severity: error|warning, message, file, line, column}"
        }
      },
      message: %Schema{type: :string, nullable: true},
      loaded: %Schema{type: :boolean, description: "every node loads it (now and at boot)"},
      loaded_here: %Schema{type: :boolean, description: "loaded on the node that answered"},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(v),
    do:
      v
      |> Map.take(@fields)
      |> Map.merge(%{
        loaded_here: ElixirHooks.loaded?(v.id),
        created_at: v.inserted_at,
        updated_at: v.updated_at
      })

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "scv_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "ldap-sync",
          number: 1,
          status: "ready",
          elixir_module: "Elixir.KetHooks.V3f2a9c01d4e5b6a7",
          bundle_sha256: String.duplicate("ab", 32),
          bundle_bytes: 2_048,
          source_sha256: String.duplicate("cd", 32),
          manifest: %{
            hooks: [%{id: "crash.report", options: %{priority: 10}}],
            ext_functions: ["ldap_lookup"],
            capabilities: ["users:read"]
          },
          diagnostics: [],
          message: "first version",
          loaded: false,
          loaded_here: false,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-11-21T10:00:00.000Z",
          updated_at: "2026-11-21T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def project_input(title, extra, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.merge(
          %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
          extra
        ),
      required: [:project_id | required],
      additionalProperties: false
    }

  @doc false
  def id, do: %Schema{type: :string, description: "`scv_` id of the Elixir hook version"}

  @doc false
  def changed(v, field, old), do: %{:id => [nil, v.id], field => [old, Map.fetch!(v, field)]}
end

defmodule Ket.Ops.ElixirHooks.Create do
  @moduledoc "Op `elixir_hooks.create` (03 §13 Authoring and Build)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ElixirHooksCreateInput",
        %{
          slug: %Schema{type: :string, maxLength: 63, description: "script slug, e.g. ldap-sync"},
          files: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string},
            description:
              "file name (lowercase, .ex) => Elixir source; ≤ 50 files, ≤ 1 MB in total"
          },
          message: %Schema{type: :string, maxLength: 1000}
        },
        [:slug, :files]
      )
    )
  end

  use Ket.Op,
    name: "elixir_hooks.create",
    summary: "Build an Elixir hook version",
    description: """
    Compiles Elixir source files into a new version of an Elixir hook script (operator-only trusted code, no
    sandbox). The entry module `Hooks` does `use Ket.Hooks` and defines hooks/0 ([{hook_id, opts}], the same hook
    ids and options as JS), handle/3 (hook_id, ctx, api -> {:ok, result, effects} | {:error, reason}) and optionally
    ext_functions/0 and capabilities/0. Modules are namespaced per version (KetHooks.V<hex>.*), so versions run side
    by side. Allowed dependencies: the Ket release (Ket.Hooks.API, Elixir/OTP, Jason, Finch); no Hex installs.
    A compile error or invalid manifest stores the version with status failed and its diagnostics. Load it with
    elixir_hooks.load.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Schemas,
    http: {:post, "/api/v1/projects/:project_id/elixir_hooks"},
    risk: :write,
    toolset: :scripts,
    undo: {:inverse, "elixir_hooks.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "ldap-sync",
          files: %{
            "hooks.ex" =>
              "defmodule Hooks do\n  use Ket.Hooks\n  def hooks, do: [{\"crash.report\", priority: 10}]\n" <>
                "  def handle(\"crash.report\", _ctx, _api), do: {:ok, nil, []}\nend\n"
          },
          message: "first version"
        },
        output: Schemas.example(),
        note: "a one-hook module"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, v} <-
           ElixirHooks.create(
             opts[:target],
             Map.from_struct(input),
             actor.id || "system"
           ) do
      {:ok, Schemas.render(v), %{id: [nil, v.id], slug: [nil, v.slug], status: [nil, v.status]}}
    end
  end
end

defmodule Ket.Ops.ElixirHooks.List do
  @moduledoc "Op `elixir_hooks.list` (03 §13)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Ops.Page
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ElixirHooksListInput",
        Map.merge(Page.input(), %{slug: %Schema{type: :string, description: "only this script"}})
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ElixirHooksListOutput",
      type: :object,
      properties: %{versions: %Schema{type: :array, items: Schemas}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "elixir_hooks.list",
    summary: "List Elixir hook versions",
    description: """
    The Elixir hook versions of the project, oldest first, `limit` per page (default 50; pass `next` as `after`),
    optionally of one script `slug`. Each shows its status, manifest (hook ids, ext functions, capabilities),
    diagnostics, whether every node loads it (`loaded`) and whether the answering node has it loaded.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/elixir_hooks"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{versions: [Schemas.example()], next: nil},
        note: "every version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {vs, next}} <-
           ElixirHooks.page(
             opts[:target].project_id,
             Page.opts(input) ++ [slug: input.slug]
           ),
         do: {:ok, %{versions: Enum.map(vs, &Schemas.render/1), next: next}}
  end
end

defmodule Ket.Ops.ElixirHooks.Get do
  @moduledoc "Op `elixir_hooks.get` (03 §13)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Scripts.ElixirHooks

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("ElixirHooksGetInput", %{id: Schemas.id()}, [:id]))
  end

  use Ket.Op,
    name: "elixir_hooks.get",
    summary: "Get an Elixir hook version",
    description: """
    One Elixir hook version of the project: status, generated module namespace, archive hash and size, manifest,
    build diagnostics (compile errors and warnings with file and line), and its load state.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Schemas,
    http: {:get, "/api/v1/projects/:project_id/elixir_hooks/:id"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "scv_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.example(),
        note: "one version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- ElixirHooks.get(opts[:target].project_id, input.id),
         do: {:ok, Schemas.render(v)}
  end
end

defmodule Ket.Ops.ElixirHooks.Load do
  @moduledoc "Op `elixir_hooks.load` (03 §13 Loading)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Scripts.ElixirHooks

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("ElixirHooksLoadInput", %{id: Schemas.id()}, [:id]))
  end

  use Ket.Op,
    name: "elixir_hooks.load",
    summary: "Load an Elixir hook version",
    description: """
    Loads a ready Elixir hook version into the running server on every node (`:code.load_binary`, no restart) and
    marks it loaded, so nodes also load it when they start. The answering node loads it before replying: a load
    error fails the call; other nodes load it right after. Loading an already loaded version reloads it. Loaded
    code runs inside the server with full access (trusted, no sandbox); handlers reach it through the environment's
    hook registry.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Schemas,
    http: {:post, "/api/v1/projects/:project_id/elixir_hooks/:id/load"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    undo: {:inverse, "elixir_hooks.unload"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "scv_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.example(%{loaded: true, loaded_here: true}),
        note: "load everywhere"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- ElixirHooks.load(opts[:target].project_id, input.id),
         do: {:ok, Schemas.render(v), Schemas.changed(v, :loaded, false)}
  end
end

defmodule Ket.Ops.ElixirHooks.Unload do
  @moduledoc "Op `elixir_hooks.unload` (03 §13 Loading)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ElixirHooksUnloadInput",
        %{
          id: Schemas.id(),
          delay_ms: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 86_400_000,
            description: "keep it loaded this long first (default 0)"
          }
        },
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "elixir_hooks.unload",
    summary: "Unload an Elixir hook version",
    description: """
    Unloads an Elixir hook version from every node without a restart and clears its loaded flag: new invocations
    fail as unavailable (the hook's fail mode applies), invocations in flight finish on the code they started on,
    then its modules are purged. `delay_ms` keeps it loaded that long first, e.g. 600000 after its last deployment
    ends. The version stays stored and can be loaded again.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Schemas,
    http: {:post, "/api/v1/projects/:project_id/elixir_hooks/:id/unload"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    undo: {:inverse, "elixir_hooks.load"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "scv_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.example(),
        note: "unload now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <-
           ElixirHooks.unload(opts[:target].project_id, input.id, input.delay_ms || 0),
         do: {:ok, Schemas.render(v), Schemas.changed(v, :loaded, true)}
  end
end

defmodule Ket.Ops.ElixirHooks.Delete do
  @moduledoc "Op `elixir_hooks.delete` (03 §13)."
  alias Ket.Ops.ElixirHooks.Schemas
  alias Ket.Scripts.ElixirHooks

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("ElixirHooksDeleteInput", %{id: Schemas.id()}, [:id])
    )
  end

  use Ket.Op,
    name: "elixir_hooks.delete",
    summary: "Delete an Elixir hook version",
    description: """
    Deletes an Elixir hook version and its stored compiled archive for good. A loaded version is a conflict:
    unload it first.
    """,
    permission: "instance:admin",
    scope: :project,
    input: Input,
    output: Schemas,
    http: {:delete, "/api/v1/projects/:project_id/elixir_hooks/:id"},
    risk: :destructive,
    confirm: :destructive,
    undo: :irreversible,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          id: "scv_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.example(),
        note: "drop a version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- ElixirHooks.delete(opts[:target].project_id, input.id),
         do: {:ok, Schemas.render(v), %{id: [v.id, nil]}}
  end
end

defmodule Ket.Ops.ElixirHooks.Test do
  @moduledoc "Op `elixir_hooks.test` (03 §13 Testing): a dry run of one hook."
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ElixirHooksTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`) whose data reads see"
        },
        id: %Schema{type: :string, description: "`scv_` id of the Elixir hook version"},
        hook: %Schema{
          type: :string,
          description: "hook id the version handles, e.g. crash.report"
        },
        ctx: %Schema{type: :object, description: "the ctx snapshot to run with (string keys)"},
        capabilities: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "granted capabilities (default: the manifest's)"
        },
        timeout_ms: %Schema{
          type: :integer,
          minimum: 1,
          description: "bounded by the hook's maximum"
        }
      },
      required: [:env_id, :id, :hook],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ElixirHooksTestOutput",
      type: :object,
      properties: %{
        status: %Schema{
          type: :string,
          enum: ["ok", "error", "timeout", "killed", "invalid_result", "effect_rejected"]
        },
        result: %Schema{nullable: true, description: "the handler's result (JSON)"},
        effects: %Schema{type: :array, items: %Schema{type: :object}},
        logs: %Schema{type: :array, items: %Schema{type: :object, description: "{lvl, msg}"}},
        would_do: %Schema{
          type: :array,
          items: %Schema{type: :object, description: "{op, args}"},
          description: "writes the hook tried, not performed"
        },
        error: %Schema{type: :object, nullable: true, description: "{name, message}"},
        duration_us: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "elixir_hooks.test",
    summary: "Dry-run an Elixir hook",
    description: """
    Runs one hook of an Elixir hook version once with the given ctx in this environment, under the hook's deadline
    and heap limit, through a dry-run API: reads (users, KV, flags, cohorts, ...) run against the environment,
    writes (KV, events, props, flag overrides, net.fetch, ...) are not performed but returned as would_do. Returns
    the status (ok, error, timeout, killed, invalid_result, effect_rejected), the result and effects (checked like
    a real invocation), logs and duration. A version not loaded on the answering node is loaded for the call only.
    Ket functions the module calls directly are not intercepted: they run for real.
    """,
    permission: "instance:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/elixir_hooks/:id/test"},
    risk: :write,
    toolset: :scripts,
    dry_run: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "scv_01h455vb4pex5vsknk084sn02q",
          hook: "crash.report",
          ctx: %{"crash" => %{"id" => "crs_01h455vb4pex5vsknk084sn02q"}}
        },
        output: %{
          status: "ok",
          result: nil,
          effects: [%{"t" => "crash.set_priority", "v" => 5}],
          logs: [],
          would_do: [],
          error: nil,
          duration_us: 180
        },
        note: "one dry run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <-
           ElixirHooks.test(opts[:target], input.id,
             hook: input.hook,
             ctx: input.ctx,
             capabilities: input.capabilities,
             timeout_ms: input.timeout_ms
           ),
         do: {:ok, r, %{id: [nil, input.id], hook: [nil, input.hook], status: [nil, r.status]}}
  end
end
