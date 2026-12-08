defmodule Ket.Ops.UiKit.Compile do
  @moduledoc "Op `ui_kit.compile` (19 §6, §14): compile an item at a ref or a working set of unsaved files."
  alias Ket.Error
  alias Ket.Git.Object
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias Ket.UiKit.Compile, as: UiCompile
  alias Ket.UiKit.{Manifest, Source, Vendor}
  alias OpenApiSpex.Schema

  @item_path ~r"\Aui/([a-z_]+)/([a-z0-9][a-z0-9_-]{0,63})\z"
  @email_path ~r"\Atemplates/([A-Za-z0-9][A-Za-z0-9_.-]{0,127})/email\.tsx\z"

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitCompileInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        ref: GitSchemas.rev(),
        env_id: %Schema{
          type: :string,
          description: "without ref: the item in this env's deployed commit"
        },
        files: %Schema{
          type: :array,
          maxItems: 200,
          description: "unsaved changes over the item's files at the ref (a new item: its files)",
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{
                type: :string,
                minLength: 1,
                maxLength: 1024,
                description: "relative to the item"
              },
              content: %Schema{type: :string},
              encoding: %Schema{type: :string, enum: ["utf-8", "base64"]},
              delete: %Schema{type: :boolean}
            },
            required: [:path],
            additionalProperties: false
          }
        },
        typecheck: %Schema{
          type: :string,
          enum: ["required", "advisory", "off"],
          description: "default: the project's ui.require_typecheck"
        },
        inline: %Schema{
          type: :boolean,
          description:
            "also return every compiled file's content in build.inline (the dashboard's live preview)"
        }
      },
      required: [:project_id, :item],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitCompileOutput",
      type: :object,
      properties: %{
        path: %Schema{type: :string},
        kind: %Schema{type: :string},
        commit: %Schema{
          type: :string,
          nullable: true,
          description: "the revision compiled (null: files only)"
        },
        status: %Schema{type: :string, enum: ["ready", "failed"]},
        diagnostics: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "{file, line, col, severity, code, message} from the manifest check, tsc, esbuild, Tailwind, the kind contract and the budget"
        },
        build: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "entry, chunks, css, assets [{path, file, bytes}], runtime {family, imports, files}, integrity {file: sha384}, sizes {js_gz, css_gz, total_gz, runtime_gz, assets, budget_kb}, modules [{path, bytes}]; with inline: inline {file: {encoding, content}}"
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.compile",
    summary: "Compile a UI Kit item",
    description: """
    Compiles a UI Kit item on the server exactly as a push does (manifest check, tsc, esbuild against the vendored
    allow-list, Tailwind, kind contracts, size budget) and returns its diagnostics and sizes, without committing.
    item is a `uik_` id or repo path; the files are those at ref (default HEAD) or, without ref, at env_id's deployed
    commit, with files applied over them (content, or delete true): unsaved editor changes, or every file of a new
    item not pushed yet (ui/<kind>/<name> or templates/<key>/email.tsx). Without files the compiled files are stored
    and build lists them by content hash with SRI; inline true also returns their contents (build.inline) for a
    preview. status failed when any diagnostic is an error. Nothing is fetched from the network.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ui-kit/compile"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          project_id: View.ids().prj,
          item: "ui/consent_banner/soft",
          files: [%{path: "index.tsx", content: "export default () => null\n"}]
        },
        output: %{
          path: "ui/consent_banner/soft",
          kind: "consent_banner",
          commit: GitSchemas.sha(),
          status: "failed",
          diagnostics: [
            %{
              "file" => "ui/consent_banner/soft",
              "line" => 1,
              "col" => 1,
              "severity" => "error",
              "code" => "consent_reject_missing",
              "message" =>
                "the banner needs a reachable deny action: actions.denyAll() or data-ket-action=\"denyAll\""
            }
          ],
          build: nil
        },
        note: "an unsaved banner without a deny action"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id

    with {:ok, path} <- path(pid, input.item),
         {:ok, kind} <- kind(path),
         {:ok, commit, items, base} <- base(actor, t, input, path),
         {:ok, files} <- overlay(base, input.files || []) do
      it =
        Map.get(items, path) ||
          %{kind: kind, name: Path.basename(path), sha: <<0::160>>, type: :tree}

      {status, diags, build} = compile(pid, path, it, Map.put(items, path, it), files, input)

      {:ok,
       %{
         path: path,
         kind: kind,
         commit: commit && Object.hex(commit),
         status: status,
         diagnostics: diags,
         build: build
       }}
    end
  end

  defp compile(pid, path, it, items, files, input) do
    ctx = %{
      components: names(items, "component"),
      kits: for({p, %{kind: "survey_kit"}} <- items, into: MapSet.new(), do: p),
      packages: Vendor.extra_names()
    }

    with {:ok, out, warnings} <- Manifest.check(it.kind, path, files, ctx),
         {:ok, build, cwarn} <-
           UiCompile.run(%{
             project_id: pid,
             kind: it.kind,
             path: path,
             files: files,
             manifest: out,
             components: Source.component_files_of(pid, files, items),
             typecheck: typecheck(pid, input.typecheck),
             store: input.files in [nil, []],
             inline: input.inline == true
           }) do
      {"ready", warnings ++ cwarn, build}
    else
      {:error, diags} -> {"failed", diags, nil}
    end
  end

  defp names(items, kind),
    do: for({_, %{kind: ^kind, name: n}} <- items, into: MapSet.new(), do: n)

  defp typecheck(pid, nil), do: Source.typecheck(pid)
  defp typecheck(_pid, mode), do: String.to_existing_atom(mode)

  # an item row, or a path (a new item before its first push)
  defp path(pid, ref) do
    case UiKit.get(pid, ref) do
      {:ok, i} ->
        {:ok, i.path}

      {:error, _} = e ->
        if String.starts_with?(ref, "uik_"), do: e, else: {:ok, String.trim(ref, "/")}
    end
  end

  defp kind(path) do
    case {Regex.run(@item_path, path), Regex.match?(@email_path, path)} do
      {[_, k, _], _} when k != "email" ->
        if k in Manifest.kinds(), do: {:ok, k}, else: kind_error()

      {nil, true} ->
        {:ok, "email"}

      _ ->
        kind_error()
    end
  end

  defp kind_error,
    do:
      {:error,
       Error.new(:invalid_input, "item must be ui/<kind>/<name> or templates/<key>/email.tsx", %{
         field: "item"
       })}

  # {commit | nil, the scanned items, the item's files at the commit}
  defp base(actor, t, input, path) do
    case View.commit_of(actor, t, input.ref, input.env_id) do
      {:ok, commit} ->
        {items, _} = Source.scan(t.project_id, commit)

        {:ok, commit, items, item_files(t.project_id, items[path])}

      # an empty repo: the files alone
      {:error, %Error{code: :not_found}} when input.files not in [nil, []] ->
        {:ok, nil, %{}, %{}}

      e ->
        e
    end
  end

  defp item_files(_pid, nil), do: %{}
  defp item_files(pid, it), do: Map.new(Source.files(pid, it), fn {p, {_, b}} -> {p, b} end)

  defp overlay(base, files) do
    Enum.reduce_while(files, {:ok, base}, fn f, {:ok, acc} ->
      rel = String.trim(f.path, "/")

      cond do
        ".." in String.split(rel, "/") ->
          {:halt,
           {:error, Error.new(:invalid_input, "#{f.path} leaves the item", %{field: "files"})}}

        Map.get(f, :delete) == true ->
          {:cont, {:ok, Map.delete(acc, rel)}}

        Map.get(f, :encoding) == "base64" ->
          put_base64(f, rel, acc)

        true ->
          {:cont, {:ok, Map.put(acc, rel, f.content || "")}}
      end
    end)
  end

  defp put_base64(f, rel, acc) do
    case Base.decode64(f.content || "") do
      {:ok, bin} ->
        {:cont, {:ok, Map.put(acc, rel, bin)}}

      :error ->
        {:halt,
         {:error, Error.new(:invalid_input, "#{f.path}: invalid base64", %{field: "files"})}}
    end
  end
end

defmodule Ket.Ops.UiKit.VendorList do
  @moduledoc "Op `ui_kit.vendor_list` (19 §5, §14): the libraries UI items may import."
  alias Ket.Ops.Page
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit.Vendor
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitVendorListInput",
      type: :object,
      properties:
        Map.put(Page.input(), :project_id, %Schema{
          type: :string,
          description: "Project id (`prj_...`)"
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Package do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiVendorPackage",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        version: %Schema{type: :string},
        license: %Schema{type: :string, nullable: true},
        source: %Schema{type: :string, enum: ["bundled", "ket", "admin"]},
        active: %Schema{
          type: :boolean,
          description: "the version compiles use (the newest of a name)"
        },
        integrity: %Schema{type: :string, nullable: true},
        dependencies: %Schema{type: :object, nullable: true, additionalProperties: true},
        added_by: %Schema{type: :string, nullable: true},
        added_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitVendorListOutput",
      type: :object,
      properties: %{
        packages: %Schema{type: :array, items: Package},
        lock_sha: %Schema{
          type: :string,
          nullable: true,
          description:
            "the vendor state compiles are cached by; null when the vendor directory is unusable"
        },
        vendor_error: %Schema{type: :string, nullable: true},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.vendor_list",
    summary: "List the UI Kit library allow-list",
    description: """
    The packages UI Kit items may import, with versions and licences: the allow-list bundled with Ket (preact,
    react, react-dom, motion, lucide-react, clsx, react-email, @react-email/render), Ket's own @ket/ui-kit, and the
    packages an instance admin vendored (ui_kit.vendor_add; per name the newest version is active). Anything else is
    a compile error (ui_import_not_allowed). lock_sha identifies the vendor state; vendor_error says why compiles
    cannot run (no lock, a file that does not match it). Paged by name with limit and after.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/vendor"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, limit: 2},
        output: %{
          packages: [
            %{
              name: "@ket/ui-kit",
              version: "1.0.0",
              license: "AGPL-3.0-only",
              source: "ket",
              active: true
            },
            %{name: "clsx", version: "2.1.1", license: "MIT", source: "bundled", active: true}
          ],
          lock_sha: String.duplicate("ab", 32),
          vendor_error: nil,
          next: "clsx@2.1.1"
        },
        note: "the first page"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    {lock_sha, err} =
      case Vendor.state() do
        {:ok, st} -> {st.lock_sha, nil}
        {:error, e} -> {nil, e.message}
      end

    active = MapSet.new(Vendor.active_extras(), &{&1.name, &1.version})

    all =
      ([
         %{
           name: "@ket/ui-kit",
           version: "1.0.0",
           license: "AGPL-3.0-only",
           source: "ket",
           active: true
         }
       ] ++
         for(
           {n, v, l} <- Vendor.pins(),
           do: %{name: n, version: v, license: l, source: "bundled", active: true}
         ) ++
         Enum.map(Vendor.extras(), &extra(&1, active)))
      |> Enum.sort_by(&{&1.name, &1.version})

    limit = input.limit || 50
    rest = if input.after, do: Enum.drop_while(all, &(id(&1) <= input.after)), else: all
    page = Enum.take(rest, limit)
    next = if length(rest) > limit, do: id(List.last(page))

    {:ok, %{packages: page, lock_sha: lock_sha, vendor_error: err, next: next}}
  end

  defp id(p), do: "#{p.name}@#{p.version}"

  @doc false
  def extra(p, active),
    do: %{
      name: p.name,
      version: p.version,
      license: p.license,
      source: "admin",
      active: MapSet.member?(active, {p.name, p.version}),
      integrity: p.integrity,
      dependencies: p.dependencies,
      added_by: p.added_by,
      added_at: p.inserted_at
    }
end

defmodule Ket.Ops.UiKit.VendorAdd do
  @moduledoc "Op `ui_kit.vendor_add` (19 §5, §14): vendor one npm package for every project's UIs."
  alias Ket.Error
  alias Ket.Ops.UiKit.VendorList
  alias Ket.UiKit.Vendor
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitVendorAddInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        package: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 214,
          description: "npm package name"
        },
        version: %Schema{type: :string, minLength: 5, maxLength: 80, description: "exact version"}
      },
      required: [:org_id, :package, :version],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitVendorAddOutput",
      type: :object,
      properties: %{
        package: VendorList.Package,
        missing: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "dependencies that are neither bundled nor vendored: vendor them too"
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.vendor_add",
    summary: "Vendor an npm package for UI Kit items",
    description: """
    Adds npm package@version (exact) to the UI Kit allow-list of every project on this instance: Ket downloads the
    tarball once from the configured registry (KET_UI_NPM_REGISTRY), checks the registry integrity, refuses
    packages with install scripts or native code and stores it; compiles never touch the network. Pinned for good: a
    new version is a new entry and becomes the one compiles use. missing lists dependencies to vendor as well.
    Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ui-kit/vendor"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          package: "canvas-confetti",
          version: "1.9.3"
        },
        output: %{
          package: %{
            name: "canvas-confetti",
            version: "1.9.3",
            license: "ISC",
            source: "admin",
            active: true,
            integrity: "sha512-" <> String.duplicate("A", 86) <> "==",
            dependencies: %{},
            added_by: "mem_01h455vb4pex5vsknk084sn02q",
            added_at: "2026-12-01T10:00:00.000000Z"
          },
          missing: []
        },
        note: "a small animation library"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    case Vendor.fetch(input.package, input.version) do
      {:ok, attrs} -> {:ok, Keyword.put(opts, :fetched, attrs)}
      {:error, %Error{}} = e -> e
    end
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, attrs} <- fetched(input, opts[:fetched]),
         {:ok, row} <- Vendor.insert(attrs, actor.id) do
      active = MapSet.new([{row.name, row.version}])
      {:ok, %{package: VendorList.extra(row, active), missing: attrs.missing}}
    end
  end

  # inside an outer transaction prepare/3 is skipped: fetch now
  defp fetched(input, nil), do: Vendor.fetch(input.package, input.version)
  defp fetched(_input, attrs), do: {:ok, attrs}
end
