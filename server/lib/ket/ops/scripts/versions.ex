defmodule Ket.Ops.ScriptVersions.Create do
  @moduledoc "Op `script_versions.create` (03 §9.2, §18): uploads sources; the server builds them asynchronously."
  alias Ket.Error
  alias Ket.Ops.Scripts.{Schemas, Version}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema
  require Ket.Actor

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsCreateInput",
        %{
          script_id: Schemas.script_ref(),
          files: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string},
            description:
              "path => source text (.ts/.js/.mts/.mjs/.tsx/.jsx/.json, <= 1 MB together, <= 200 files); for an elixir script .ex files with the entry module Hooks; for an external script only ket.external.json: {hooks: [{id, durable?, cron?, timezone?, node?}], external: {integration, path | url, target?, mode: async | reply, timeout_ms?, pii?: masked | full}}"
          },
          plugin: %Schema{
            type: :string,
            description:
              "elixir scripts: deploy this loaded KET_PLUGINS_DIR app instead of files (stable track only)"
          },
          entry: %Schema{type: :string, description: "entry file in `files` (default index.ts)"},
          package_json: %Schema{
            type: :object,
            description: "optional package.json; `dependencies` give the npm ranges (else latest)"
          },
          lock: %Schema{
            type: :object,
            description:
              "a deps lock to reuse (as `ket dev` writes it, or a version's `deps`); default: the previous version's"
          },
          update_deps: %Schema{
            type: :boolean,
            description: "re-resolve every npm import instead of reusing the lock"
          },
          message: %Schema{type: :string, maxLength: 500},
          api_version: %Schema{
            type: :string,
            description: "script API version (default: the newest)"
          }
        },
        [:script_id]
      )
    )
  end

  use Ket.Op,
    name: "script_versions.create",
    summary: "Upload and build a script version",
    description: """
    Uploads a script's source files (entry index.ts, any npm package imported by name: resolved through esm.sh and
    pinned in the version's deps) and starts the server-side build: bundle, type-check (advisory unless the project
    requires it), manifest extraction in a sandbox (hooks, capabilities, schedules). Returns at once with status
    building; poll script_versions.get with wait_ms until ready or failed (diagnostics say why). A rebuild reuses
    the previous version's pinned imports while they satisfy the ranges; update_deps re-resolves them. An elixir
    script's version (Elixir hook modules, or a loaded plugin) builds synchronously and returns ready or failed. An
    external script's version is only its ket.external.json, checked at once: a hook an external tool may not
    handle (external_mode null in scripts.hooks_catalog) is refused with reason hook_not_external.
    """,
    permission: "scripts:write",
    scope: :project,
    input: Input,
    output: Version,
    http: {:post, "/api/v1/projects/:project_id/scripts/:script_id/versions"},
    risk: :write,
    toolset: :scripts,
    core: true,
    inert: true,
    long_running: true,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          script_id: "welcome-mail",
          files: %{
            "index.ts" =>
              "capabilities({ kv: \"write\" });\nevents.event(\"signup\").trigger = async (ctx) => { await ctx.user.kv.set(\"welcomed\", true); };\n"
          },
          message: "send the welcome mail on signup"
        },
        output: %{
          Schemas.version_example("building")
          | bundle_sha256: nil,
            bundle_bytes: nil,
            sourcemap_sha256: nil,
            manifest: %{},
            deps: %{},
            build_ms: nil
        },
        note: "202: building"
      },
      %{
        input: %{
          project_id: Schemas.ids().prj,
          script_id: "orders-to-n8n",
          files: %{
            "ket.external.json" =>
              ~s({"hooks":[{"id":"events.trigger.background:order_paid","durable":true}],"external":{"integration":"n8n","path":"orders","mode":"async"}})
          }
        },
        output:
          Map.merge(Schemas.version_example(), %{
            number: 1,
            bundle_sha256: nil,
            bundle_bytes: nil,
            sourcemap_sha256: nil,
            manifest: %{
              hooks: [
                %{
                  id: "events.trigger.background:order_paid",
                  options: %{durable: true, timeoutMs: 10_000}
                }
              ],
              capabilities: %{},
              schedules: [],
              external: %{
                integration: "n8n",
                path: "orders",
                mode: "async",
                timeout_ms: 10_000,
                pii: "masked"
              }
            },
            deps: %{},
            message: nil,
            build_ms: 0
          }),
        note: "an external script: ready at once"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = Ket.Op.params(input)

    with {:ok, s} <- Store.get_script(opts[:target].project_id, input.script_id),
         :ok <- elixir_gate(actor, s, opts[:proposal]),
         {:ok, v} <- Store.create_version(s, params, actor.id) do
      {:ok, Schemas.render_version(v),
       %{
         script_id: [nil, s.id],
         number: [nil, v.number],
         files: [nil, Map.keys(params[:files] || %{})]
       }}
    end
  end

  # `inert` holds for JS only: an elixir version compiles in the BEAM at upload, so a model needs a human's approval
  # `proposal`: a card a member approved for this very call (`Ket.Ops.Proposals.claim/3`)
  defp elixir_gate(_actor, _script, %{op: "script_versions.create"}), do: :ok

  defp elixir_gate(actor, %{runtime: :elixir}, _proposal) when Ket.Actor.is_model(actor),
    do:
      {:error,
       Error.new(
         :confirmation_required,
         "script_versions.create of an elixir script needs a human approval"
       )}

  defp elixir_gate(_actor, _script, _proposal), do: :ok
end

defmodule Ket.Ops.ScriptVersions.List do
  @moduledoc "Op `script_versions.list` (03 §18)."
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.{Schemas, Version}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsListInput",
        Map.merge(Page.input(), %{
          script_id: Schemas.script_ref(),
          status: %Schema{type: :string, enum: ["building", "ready", "failed"]}
        }),
        [:script_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptVersionsListOutput",
      type: :object,
      properties: %{versions: %Schema{type: :array, items: Version}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "script_versions.list",
    summary: "List a script's versions",
    description: """
    The versions of a script, newest first (`limit` per page, default 50; pass `next` as `after`), optionally only
    one status. Each has its manifest, pinned deps and build diagnostics.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/scripts/:script_id/versions"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, script_id: "welcome-mail", status: "ready"},
        output: %{versions: [Schemas.version_example()], next: nil},
        note: "ready versions"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project = opts[:target].project_id

    with {:ok, s} <- Store.get_script(project, input.script_id),
         {:ok, {vs, next}} <-
           Store.list_versions(
             project,
             s.id,
             Page.opts(input) ++ [status: input.status && String.to_existing_atom(input.status)]
           ),
         do: {:ok, %{versions: Enum.map(vs, &Schemas.render_version/1), next: next}}
  end
end

defmodule Ket.Ops.ScriptVersions.Get do
  @moduledoc "Op `script_versions.get` (03 §18)."
  alias Ket.Ops.Scripts.{Schemas, Version}
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsGetInput",
        %{
          id: %Schema{type: :string, description: "`scv_` id"},
          wait_ms: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 60_000,
            description:
              "while the version is building, wait up to this long for the build to finish"
          }
        },
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "script_versions.get",
    summary: "Get a script version",
    description: """
    One version with its status, manifest, pinned deps, diagnostics and the hooks it registers. With wait_ms a
    building version is awaited up to that long (at most 60 s), so a caller can create then wait in two calls.
    Type-check diagnostics may be attached shortly after ready.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Version,
    http: {:get, "/api/v1/projects/:project_id/script_versions/:id"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: Schemas.ids().scv, wait_ms: 30_000},
        output:
          Map.put(Schemas.version_example(), :hooks, [
            %{
              hook_id: "events.trigger:signup",
              durable: false,
              timeout_ms: 50,
              priority: 100,
              options: %{}
            }
          ]),
        note: "wait for the build"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <-
           Store.get_version(opts[:target].project_id, input.id, input.wait_ms || 0) do
      hooks = Enum.map(Store.hooks(v.id), &Schemas.render_hook/1)
      {:ok, Map.put(Schemas.render_version(v), :hooks, hooks)}
    end
  end
end

defmodule Ket.Ops.ScriptVersions.Diff do
  @moduledoc "Op `script_versions.diff` (03 §18)."
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsDiffInput",
        %{
          from: %Schema{type: :string, description: "`scv_` id of the older version"},
          to: %Schema{type: :string, description: "`scv_` id of the newer version"}
        },
        [:from, :to]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptVersionsDiffOutput",
      type: :object,
      properties: %{
        from: %Schema{type: :string},
        to: %Schema{type: :string},
        files: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{type: :string},
              status: %Schema{type: :string, enum: ["added", "removed", "changed"]},
              patch: %Schema{
                type: :string,
                description: "unified line diff, 3 lines of context, hunks split by ..."
              }
            }
          }
        },
        package_json_changed: %Schema{type: :boolean},
        hooks: %Schema{
          type: :object,
          properties: %{
            added: %Schema{type: :array, items: %Schema{type: :string}},
            removed: %Schema{type: :array, items: %Schema{type: :string}},
            cached: %Schema{
              type: :array,
              description:
                "hooks of `to` declared with deps (cached results, read-only bridge): {hook, deps, cache_ttl_ms}",
              items: %Schema{type: :object}
            }
          }
        },
        capabilities: %Schema{
          type: :object,
          properties: %{
            escalation: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description:
                "what deploying `to` over `from` needs scripts:grant for, e.g. connectors.main: write"
            },
            removed: %Schema{type: :array, items: %Schema{type: :string}}
          }
        },
        deps: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              package: %Schema{type: :string},
              from: %Schema{type: :string, nullable: true},
              to: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "script_versions.diff",
    summary: "Diff two script versions",
    description: """
    What changed between two versions of one script: files added, removed or changed with a unified diff, whether
    package.json changed, hooks added and removed, the capability escalation a deploy would need scripts:grant for
    (and capabilities dropped), and npm packages whose pinned version changed.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/script_versions/:from/diff/:to"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, from: Schemas.ids().scv0, to: Schemas.ids().scv},
        output: %{
          from: Schemas.ids().scv0,
          to: Schemas.ids().scv,
          files: [
            %{
              path: "index.ts",
              status: "changed",
              patch: "-capabilities({});\n+capabilities({ kv: \"write\" });"
            }
          ],
          package_json_changed: false,
          hooks: %{
            added: ["events.trigger:signup"],
            removed: [],
            cached: [
              %{
                hook: "ai.onRequest.initialPickModel",
                deps: ["user.flags.new-router"],
                cache_ttl_ms: nil
              }
            ]
          },
          capabilities: %{escalation: ["kv: write"], removed: []},
          deps: [%{package: "nanoid", from: "5.1.5", to: "5.1.6"}]
        },
        note: "older to newer"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Store.diff(opts[:target].project_id, input.from, input.to)
end

defmodule Ket.Ops.ScriptVersions.Files do
  @moduledoc "Op `script_versions.files` (03 §18, Added Milestone F): the sources of one version."
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsFilesInput",
        %{id: %Schema{type: :string, description: "`scv_` id"}},
        [:id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptVersionsFilesOutput",
      type: :object,
      required: [:id, :files],
      properties: %{
        id: %Schema{type: :string},
        files: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "path relative to the script directory → source text"
        },
        package_json: %Schema{type: :object, nullable: true, additionalProperties: true}
      }
    })
  end

  use Ket.Op,
    name: "script_versions.files",
    summary: "Get a script version's sources",
    description: """
    The source files of one built version exactly as they were built (paths relative to the script directory) and
    its package.json. Use it to read or compare old code side by side; script_versions.diff gives unified patches.
    A version whose sources are no longer in storage answers unavailable.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/script_versions/:id/files"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: Schemas.ids().scv},
        output: %{
          id: Schemas.ids().scv,
          files: %{"index.ts" => "hooks.on(\"events.trigger:signup\", async (ctx) => {});
"},
          package_json: %{"dependencies" => %{"nanoid" => "5.1.6"}}
        },
        note: "an old version's code"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Store.version_files(opts[:target].project_id, input.id)
end

defmodule Ket.Ops.ScriptVersions.NpmTypes do
  @moduledoc "Op `script_versions.npm_types` (08 §2.4, Added Milestone F): editor types of the pinned imports."
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ScriptVersionsNpmTypesInput",
        %{id: %Schema{type: :string, description: "`scv_` id"}},
        [:id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptVersionsNpmTypesOutput",
      type: :object,
      required: [:id, :files, :packages, :truncated],
      properties: %{
        id: %Schema{type: :string},
        files: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description:
            "`node_modules/<pkg>/<path>` → declaration text (plus each package's package.json)"
        },
        packages: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              version: %Schema{type: :string, nullable: true},
              typed: %Schema{type: :boolean, description: "false: no types were found or fetched"}
            }
          }
        },
        truncated: %Schema{type: :boolean, description: "the 300 file / 8 MB / 30 s cap was hit"}
      }
    })
  end

  use Ket.Op,
    name: "script_versions.npm_types",
    summary: "Get the npm types of a script version",
    description: """
    The TypeScript declaration files of a version's pinned npm imports (its deps lock), laid out under
    node_modules/<pkg>/ so an editor can type-check `import x from "pkg"` against the exact versions the bundle
    uses. Fetched from esm.sh (KET_ESM_URL) on first use and cached; packages without published types come back
    with typed false. Capped at 300 files and 8 MB (truncated true).
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/script_versions/:id/npm_types"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: Schemas.ids().scv},
        output: %{
          id: Schemas.ids().scv,
          files: %{
            "node_modules/nanoid/index.d.ts" =>
              "export declare function nanoid(size?: number): string;
",
            "node_modules/nanoid/package.json" => ~s({"name":"nanoid","types":"index.d.ts"})
          },
          packages: [%{name: "nanoid", version: "5.1.6", typed: true}],
          truncated: false
        },
        note: "one typed package"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Store.version_npm_types(opts[:target].project_id, input.id)
end
