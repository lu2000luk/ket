defmodule Ket.Ops.Scripts.HooksCatalog do
  @moduledoc "Op `scripts.hooks_catalog` (07 §3.7, §5.9 step 1): the hook families a script can register."
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.{Deployments, HookCatalog}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("ScriptsHooksCatalogInput", %{
        q: %Schema{
          type: :string,
          maxLength: 100,
          description: "only families whose id, API or trigger contains this (case-insensitive)"
        },
        registered: %Schema{
          type: :boolean,
          description:
            "also list the hook ids the project's live deployments register, in every environment"
        }
      })
    )
  end

  defmodule Hook do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptHookFamily",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "the sync (awaited) hook id"},
        background_id: %Schema{
          type: :string,
          nullable: true,
          description: "the .background (async) variant, null for sync-only families"
        },
        external_id: %Schema{
          type: :string,
          nullable: true,
          description:
            "the id a script with runtime external (n8n, Windmill, ...) registers, null when none can"
        },
        external_mode: %Schema{
          type: :string,
          nullable: true,
          enum: ["async", "reply"],
          description:
            "external.mode of that script: reply = the workflow's JSON answer is the result"
        },
        keyed: %Schema{
          type: :boolean,
          description: "the id takes :<key> (an event name, a job name)"
        },
        api: %Schema{type: :string, description: "how a script registers it"},
        fires: %Schema{type: :string},
        ctx_type: %Schema{type: :string, description: "ctx type in @ket/script-types"},
        result_type: %Schema{
          type: :string,
          nullable: true,
          description: "null: the return value is ignored"
        },
        default_timeout_ms: %Schema{type: :integer},
        max_timeout_ms: %Schema{type: :integer},
        request_path: %Schema{
          type: :boolean,
          description: "a user request waits on the sync variant"
        },
        effects: %Schema{type: :array, items: %Schema{type: :string}},
        area: %Schema{
          type: :string,
          description: "the part of Ket that calls it (ai, crashes, ...)"
        },
        fail_mode: %Schema{type: :string, enum: ["open", "closed", "log", "retry"]},
        fanout: %Schema{type: :string, description: "how several handlers combine"},
        always_durable: %Schema{
          type: :boolean,
          description: "runs inside a job; .background is an alias"
        },
        cacheable: %Schema{type: :boolean, description: "the result may be cached (ttlMs)"},
        max_handlers: %Schema{type: :integer},
        background: %Schema{
          type: :object,
          nullable: true,
          description:
            "the .background variant: timeouts (plain and durable), fail mode, effects",
          properties: %{
            default_timeout_ms: %Schema{type: :integer},
            max_timeout_ms: %Schema{type: :integer},
            durable_default_timeout_ms: %Schema{type: :integer, nullable: true},
            durable_max_timeout_ms: %Schema{type: :integer, nullable: true},
            fail_mode: %Schema{type: :string},
            effects: %Schema{type: :array, items: %Schema{type: :string}}
          }
        }
      }
    })
  end

  defmodule Registered do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptHookRegistration",
      type: :object,
      properties: %{
        hook: %Schema{type: :string, description: "the hook id, e.g. events.trigger:signup"},
        family: %Schema{type: :string},
        variant: %Schema{type: :string, enum: ["sync", "background"]},
        key: %Schema{type: :string, nullable: true},
        env_id: %Schema{type: :string},
        script: %Schema{type: :string, description: "script slug"},
        script_name: %Schema{type: :string},
        script_id: %Schema{type: :string},
        version: %Schema{type: :integer, description: "the deployed version number"},
        track: %Schema{type: :string, enum: ["stable", "canary"]}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsHooksCatalogOutput",
      type: :object,
      properties: %{
        grammar: %Schema{type: :string},
        hooks: %Schema{type: :array, items: Hook},
        registered: %Schema{
          type: :array,
          items: Registered,
          description: "with registered: true, one row per (environment, deployment, hook id)"
        }
      },
      required: [:grammar, :hooks]
    })
  end

  use Ket.Op,
    name: "scripts.hooks_catalog",
    summary: "List the script hooks",
    description: """
    Every hook family a script can register (03 §6): its id, how the script registers it (api), what fires it,
    the ctx and result types in @ket/script-types, the default and max timeout, the effects it may return, and
    its .background variant. Hooks are sync (awaited, may change the call: e.g. set a conversation's model) by
    default; a script that only records, notifies or calls out should register the .background id so it never
    adds latency (R-5). Keyed ids take :<key>, e.g. events.trigger.background:signup. Filter with q. With
    registered: true it also lists the hook ids the project's live deployments register (keyed instances such as
    jobs.run:<name>), per environment, with the script and its deployed version.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/script_hooks"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, q: "events.trigger"},
        output: %{
          grammar: "<family>[.background][:<key>]",
          hooks: [
            %{
              id: "events.trigger",
              background_id: "events.trigger.background",
              external_id: "events.trigger.background",
              external_mode: "async",
              keyed: true,
              api: "events.event(name).trigger",
              fires: "an ingested event",
              ctx_type: "EventContext",
              result_type: nil,
              default_timeout_ms: 50,
              max_timeout_ms: 500,
              request_path: false,
              effects: [],
              area: "ingest",
              fail_mode: "log",
              fanout: "all",
              always_durable: false,
              cacheable: false,
              max_handlers: 20,
              background: %{
                default_timeout_ms: 5000,
                max_timeout_ms: 30_000,
                durable_default_timeout_ms: 30_000,
                durable_max_timeout_ms: 900_000,
                fail_mode: "log",
                effects: []
              }
            }
          ]
        },
        note: "the event hook"
      },
      %{
        input: %{project_id: Schemas.ids().prj, q: "jobs.run", registered: true},
        output: %{
          grammar: "<family>[.background][:<key>]",
          hooks: [],
          registered: [
            %{
              hook: "jobs.run:nightly",
              family: "jobs.run",
              variant: "sync",
              key: "nightly",
              env_id: "env_01h455vb4pex5vsknk084sn02q",
              script: "nightly-report",
              script_name: "Nightly report",
              script_id: "scr_01h455vb4pex5vsknk084sn02q",
              version: 4,
              track: "stable"
            }
          ]
        },
        note: "what deployed scripts register"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    q = input.q && String.downcase(input.q)

    hooks =
      for f <- HookCatalog.families(),
          q == nil or
            Enum.any?([f.id, f.api, f.fires], &(&1 |> to_string() |> String.downcase() =~ q)),
          do: family(f)

    out = %{grammar: "<family>[.background][:<key>]", hooks: hooks}

    if input.registered,
      do: {:ok, Map.put(out, :registered, registered(opts[:target].project_id, q))},
      else: {:ok, out}
  end

  # rows whose family the runtime no longer knows (an old manifest) are left out
  defp registered(project_id, q) do
    for r <- Deployments.project_hooks(project_id),
        {:ok, p} <- [HookCatalog.parse_id(r.hook)],
        q == nil or String.downcase(r.hook) =~ q,
        do:
          Map.merge(r, %{
            family: p.family,
            variant: to_string(p.variant),
            key: p.key,
            track: to_string(r.track)
          })
  end

  # the id and mode of an external script for `f` (12 §5.2)
  defp external(f) do
    case {HookCatalog.external(f, :sync), HookCatalog.external(f, :background)} do
      {nil, nil} -> {nil, nil}
      {nil, mode} -> {f.id <> ".background", to_string(mode)}
      {mode, _} -> {f.id, to_string(mode)}
    end
  end

  defp family(f) do
    bg = HookCatalog.variant(f, :background)

    {external_id, external_mode} = external(f)

    %{
      id: f.id,
      background_id: if(f.no_background, do: nil, else: f.id <> ".background"),
      external_id: external_id,
      external_mode: external_mode,
      keyed: f.keyed?,
      api: to_string(f.api),
      fires: to_string(f.fires),
      ctx_type: to_string(f.ctx_schema),
      result_type: f.sync.result_schema && to_string(f.sync.result_schema),
      default_timeout_ms: f.sync.default_timeout_ms,
      max_timeout_ms: f.sync.max_timeout_ms,
      request_path: f.request_path?,
      effects: f.sync.effects_allowed,
      area: to_string(f.call_site),
      fail_mode: to_string(f.sync.fail_mode),
      fanout: to_string(f.sync.fanout),
      always_durable: f.always_durable?,
      # computed.compute is the one family whose manifest options take ttlMs
      cacheable: f.id == "computed.compute",
      max_handlers: f.max_handlers,
      background:
        bg &&
          %{
            default_timeout_ms: bg.default_timeout_ms,
            max_timeout_ms: bg.max_timeout_ms,
            durable_default_timeout_ms: bg.durable && bg.durable.default_timeout_ms,
            durable_max_timeout_ms: bg.durable && bg.durable.max_timeout_ms,
            fail_mode: to_string(bg.fail_mode),
            effects: bg.effects_allowed
          }
    }
  end
end

defmodule Ket.Ops.Scripts.Typecheck do
  @moduledoc "Op `scripts.typecheck` (07 §3.7, §5.9 step 3): diagnostics for sources, without building them."
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.Build
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptsTypecheckInput",
        %{
          files: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string},
            description: "path => source text, as script_versions.create takes them"
          },
          entry: %Schema{type: :string, description: "entry file in `files` (default index.ts)"}
        },
        [:files]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsTypecheckOutput",
      type: :object,
      properties: %{
        source_sha: %Schema{
          type: :string,
          description:
            "sha256 of entry + files; script_versions.create of the same files has the same"
        },
        ok: %Schema{type: :boolean, description: "no error diagnostics"},
        diagnostics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            description:
              "{source: esbuild | tsc, severity, message, file?, line?, column?, code?}"
          }
        },
        ms: %Schema{type: :integer}
      },
      required: [:source_sha, :ok, :diagnostics]
    })
  end

  use Ket.Op,
    name: "scripts.typecheck",
    summary: "Type-check script sources",
    description: """
    Checks a script's sources without building or storing anything (07 §5.9): esbuild parses them (syntax, local
    imports inside the upload) and the TypeScript 7 tsc type-checks them against @ket/script-types, npm packages
    imported by name typed any. Returns ok (no error diagnostics), the diagnostics with file, line, column and the
    TS code, and source_sha. Fix and re-check until ok, then upload the same files with script_versions.create.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/script_typecheck"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          files: %{"index.ts" => "crash.report = (ctx) => ctx.nope;\n"}
        },
        output: %{
          source_sha: String.duplicate("a1", 32),
          ok: false,
          diagnostics: [
            %{
              source: "tsc",
              severity: "error",
              message: "Property 'nope' does not exist on type 'CrashContext'.",
              file: "index.ts",
              line: 1,
              column: 30,
              code: "TS2339"
            }
          ],
          ms: 240
        },
        note: "a type error"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    entry = input.entry || "index.ts"
    t0 = System.monotonic_time(:millisecond)

    with {:ok, diags} <- Build.check(input.files, entry) do
      {:ok,
       %{
         source_sha: Build.source_sha(input.files, entry),
         ok: not Enum.any?(diags, &(&1["severity"] == "error")),
         diagnostics: diags,
         ms: System.monotonic_time(:millisecond) - t0
       }}
    end
  end
end

defmodule Ket.Ops.Scripts.TestCases do
  @moduledoc "Op `scripts.test_cases` (07 §5.9 step 4): a version against sampled, recorded or fixture cases."
  alias Ket.Ops.ScriptObs.Schemas
  alias Ket.Scripts.TestCases
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsTestCasesInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        version_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "a ready `scv_` of the project (deployed or not)"
        },
        version_key: %Schema{type: :string, maxLength: 128},
        hook: %Schema{
          type: :string,
          maxLength: 200,
          description: "default: the version's only hook"
        },
        script: %Schema{
          type: :string,
          maxLength: 64,
          description: "no version: this script's deployed handler"
        },
        canary: %Schema{type: :boolean, description: "no version: the deployed canary"},
        cases: %Schema{
          type: :object,
          properties: %{
            source: %Schema{type: :string, enum: ["sample", "recorded_invocations", "fixtures"]},
            n: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 20"},
            since: %Schema{
              type: :string,
              format: :"date-time",
              description: "sample: events since (default 7 days ago)"
            },
            deployment_id: %Schema{type: :string, maxLength: 64},
            ctx: %Schema{type: :array, maxItems: 200, items: %Schema{type: :object}}
          },
          required: [:source],
          additionalProperties: false
        },
        bridge: %Schema{type: :string, enum: ["mock", "live_read"]},
        mocks: %Schema{type: :object, description: "as scripts.test takes them"},
        deadline_ms: %Schema{type: :integer, minimum: 1, maximum: 30_000}
      },
      required: [:env_id, :cases],
      additionalProperties: false
    })
  end

  defmodule Group do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptTestCasesGroup",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        count: %Schema{type: :integer},
        sample: %Schema{type: :array, items: %Schema{type: :object}}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsTestCasesOutput",
      type: :object,
      properties: %{
        version_id: %Schema{type: :string, nullable: true},
        version_key: %Schema{type: :string, nullable: true},
        hook: %Schema{type: :string},
        source: %Schema{type: :string},
        cases: %Schema{type: :integer},
        passed: %Schema{type: :integer},
        errored: %Schema{type: :integer},
        timed_out: %Schema{type: :integer},
        skipped: %Schema{type: :integer, description: "cases the harness could not build"},
        reproduced: %Schema{
          type: :integer,
          nullable: true,
          description: "recorded_invocations: cases matching the captured output"
        },
        wall_us: %Schema{type: :object, description: "{p50, p99, max}"},
        effects: %Schema{type: :array, items: Group},
        would_do: %Schema{type: :array, items: Group, description: "captured writes by op"},
        imports: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            description: "{package, version, range}: pinned esm.sh imports"
          }
        },
        failures: %Schema{
          type: :array,
          items: %Schema{type: :object, description: "{case_ref, status, error, logs}"}
        },
        results: %Schema{type: :array, items: %Schema{type: :object}}
      },
      required: [:hook, :cases, :passed, :errored, :timed_out, :failures]
    })
  end

  use Ket.Op,
    name: "scripts.test_cases",
    summary: "Test a script on many cases",
    description: """
    Runs a script version against many cases on the sandbox pool, as a dry run: writes (kv, events.trigger,
    net.fetch, ...) are captured in would_do, never applied (07 §5.9). Cases: sample (n stored events of the
    hook's event since `since`, ctx rebuilt from each; events.trigger hooks), recorded_invocations (captured
    invocations replayed exactly, of deployment_id or the hook) or fixtures (ctx objects). The version is
    version_id (a ready version, deployed or not, with its manifest's capabilities), version_key, or the deployed
    handler of hook. Returns passed / errored / timed_out counts, wall time, effects and would_do grouped with
    samples, the pinned npm imports and up to 20 failures with logs. Deploy only after passed >= 1 and errored 0.
    """,
    permission: "scripts:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/test_cases"},
    risk: :read,
    toolset: :scripts,
    core: true,
    dry_run: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          version_id: "scv_01jdc5m2v0ewsr4r3ph1yt8q9n",
          cases: %{source: "sample", n: 20}
        },
        output: %{
          version_id: "scv_01jdc5m2v0ewsr4r3ph1yt8q9n",
          version_key:
            "scv_01jdc5m2v0ewsr4r3ph1yt8q9n:3fa9c0d2e1b4:env_01h455vb4pex5vsknk084sn02q",
          hook: "events.trigger.background:signup",
          source: "sample",
          cases: 20,
          passed: 20,
          errored: 0,
          timed_out: 0,
          skipped: 0,
          reproduced: nil,
          wall_us: %{p50: 1_900, p99: 4_100, max: 4_100},
          effects: [],
          would_do: [
            %{kind: "user.kv.incr", count: 20, sample: [%{op: "user.kv.incr", key: "signups"}]}
          ],
          imports: [%{package: "left-pad", version: "1.3.0", range: "1.3.0"}],
          failures: [],
          results: [%{case_ref: "event:7f3e...", status: "ok", wall_us: 1_900}]
        },
        note: "20 sampled signups"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = Ket.Op.params(input)
    cases = params.cases |> Map.new() |> Map.reject(fn {_, v} -> is_nil(v) end)

    params =
      params
      |> Map.put(:cases, cases)
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      # 07 §5.14 control 4: the agent always sees PII masked; only a human who may grant runs undeployed live reads
      |> Map.put(
        :mask_pii,
        Ket.Actor.model?(actor) or not Ket.Authz.can?(actor, "pii:read", opts[:target])
      )
      |> Map.put(
        :live_read_undeployed,
        not Ket.Actor.model?(actor) and Ket.Authz.can?(actor, "scripts:grant", opts[:target])
      )

    TestCases.run(opts[:target], params, Keyword.take(opts, [:conn, :database]))
  end
end
