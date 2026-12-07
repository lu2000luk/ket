defmodule Ket.Ops.UiKit.List do
  @moduledoc "Op `ui_kit.list` (19 §14): the project's UI Kit items."
  alias Ket.Ops.Page
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("path or title"), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          kind: View.kind()
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitListOutput",
      type: :object,
      properties: %{items: %Schema{type: :array, items: View.Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ui_kit.list",
    summary: "List UI Kit items",
    description: """
    The project's UI Kit items: custom UIs stored in the project repo as `ui/<kind>/<name>/` directories (kinds
    survey, survey_kit, consent_banner, feedback_widget, crash_dialog, in_app, component) and React emails
    `templates/<key>/email.tsx` (kind email). An item appears once a pushed commit holds it. Each shows the version
    every env runs (its deployed commit's) and its env bindings. Filter by kind; q searches path and title.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/items"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, kind: "survey"},
        output: %{items: [View.item_example()], next: nil},
        note: "the survey templates"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {items, next}} <-
           UiKit.page(opts[:target].project_id, [kind: input.kind] ++ Page.opts(input)),
         do: {:ok, %{items: View.render_items(items), next: next}}
  end
end

defmodule Ket.Ops.UiKit.Get do
  @moduledoc "Op `ui_kit.get` (19 §14): one UI Kit item with its versions."
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref()
      },
      required: [:project_id, :item],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.get",
    summary: "Read a UI Kit item",
    description: """
    One UI Kit item by `uik_` id or repo path: kind, title (from ui.json), the version each env runs, its bindings,
    and its newest 20 versions. A version is one validated item tree (shared by every branch and env holding the
    same tree, its imported components and kit included): the manifest with defaults, entry, files, imports, kit,
    locales, variants, fixtures, sizes and the warnings of the push check.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: View.Item,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/items/:item"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, item: "ui/survey/calm-nps"},
        output: View.item_example(%{versions: [View.version_example()]}),
        note: "by path"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- UiKit.get(opts[:target].project_id, input.item) do
      [view] = View.render_items([i])
      {:ok, Map.put(view, :versions, Enum.map(UiKit.versions(i.id), &View.render_version/1))}
    end
  end
end

defmodule Ket.Ops.UiKit.Files do
  @moduledoc "Op `ui_kit.files` (19 §14): an item's files at a revision."
  alias Ket.Git.Object
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit.Source
  alias OpenApiSpex.Schema

  @max_content 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitFilesInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        ref: GitSchemas.rev(),
        env_id: %Schema{
          type: :string,
          description: "without ref: the files of this env's deployed commit"
        },
        content: %Schema{type: :boolean, description: "include file contents (default true)"}
      },
      required: [:project_id, :item],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitFilesOutput",
      type: :object,
      properties: %{
        path: %Schema{type: :string},
        commit: %Schema{type: :string},
        files: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{type: :string, description: "relative to the item directory"},
              sha: %Schema{type: :string},
              bytes: %Schema{type: :integer},
              encoding: %Schema{type: :string, enum: ["utf-8", "base64"]},
              content: %Schema{
                type: :string,
                nullable: true,
                description: "null over 1 MiB or with content false"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.files",
    summary: "Read a UI Kit item's files",
    description: """
    The files of a UI Kit item (`uik_` id or repo path) at a revision: ref (commit, branch, tag; default HEAD) or,
    without ref, the commit env_id runs. Paths are relative to the item directory (an email is its email.tsx);
    text comes as utf-8, binary assets as base64; content false lists paths, blob ids and sizes only.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/files"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, item: "ui/survey/calm-nps", ref: "main"},
        output: %{
          path: "ui/survey/calm-nps",
          commit: GitSchemas.sha(),
          files: [
            %{
              path: "ui.json",
              sha: GitSchemas.sha2(),
              bytes: 41,
              encoding: "utf-8",
              content: ~s({"kind": "survey", "title": "Calm NPS"}\n)
            }
          ]
        },
        note: "on main"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id

    with {:ok, path} <- path(pid, input.item),
         {:ok, commit} <- View.commit_of(actor, t, input.ref, input.env_id),
         {:ok, it} <- View.item_at(pid, commit, path) do
      files =
        pid
        |> Source.files(it)
        |> Enum.sort()
        |> Enum.map(fn {p, {sha, body}} -> file(p, sha, body, input.content != false) end)

      {:ok, %{path: path, commit: Object.hex(commit), files: files}}
    end
  end

  # an item row, or any path (a new item is readable at a ref before a push made its row)
  defp path(pid, ref) do
    case Ket.UiKit.get(pid, ref) do
      {:ok, i} ->
        {:ok, i.path}

      {:error, _} = e ->
        if String.starts_with?(ref, "uik_"), do: e, else: {:ok, String.trim(ref, "/")}
    end
  end

  defp file(p, sha, body, content?) do
    text? = String.valid?(body)
    keep? = content? and byte_size(body) <= @max_content

    %{
      path: p,
      sha: sha,
      bytes: byte_size(body),
      encoding: if(text?, do: "utf-8", else: "base64"),
      content:
        cond do
          not keep? -> nil
          text? -> body
          true -> Base.encode64(body)
        end
    }
  end
end

defmodule Ket.Ops.UiKit.History do
  @moduledoc "Op `ui_kit.history` (19 §14): the commits that changed an item."
  alias Ket.Ops.Git.Log
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.Page
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitHistoryInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          item: View.item_ref(),
          ref: GitSchemas.rev()
        }),
      required: [:project_id, :item],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.history",
    summary: "Commit history of a UI Kit item",
    description: """
    The commits that changed a UI Kit item's directory (or email file), newest first along first parents from ref
    (default HEAD), limit per page; pass next as after. Use ui_kit.diff to compare two of them.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Log.Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/history"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, item: "ui/survey/calm-nps"},
        output: %{commits: [GitSchemas.commit_example()], next: nil},
        note: "on HEAD"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, i} <- UiKit.get(opts[:target].project_id, input.item) do
      log =
        struct(Log.Input, %{
          project_id: input.project_id,
          ref: input.ref,
          path: i.path,
          limit: input.limit,
          after: input.after
        })

      Log.run(actor, log, opts)
    end
  end
end

defmodule Ket.Ops.UiKit.Diff do
  @moduledoc "Op `ui_kit.diff` (19 §13.5, §14): an item's changes between two revisions or versions."
  alias Ket.Ops.Git.CommitsGet
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitDiffInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        base: %Schema{
          type: :string,
          maxLength: 1024,
          description: "a revision or `uiv_` version; default the head's first parent"
        },
        head: %Schema{
          type: :string,
          maxLength: 1024,
          description: "a revision or `uiv_` version (default HEAD)"
        }
      },
      required: [:project_id, :item],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.diff",
    summary: "Diff a UI Kit item",
    description: """
    What changed in a UI Kit item between base and head: each a revision (commit, branch, tag) or a `uiv_`
    version (its first commit). Default head HEAD, base its first parent. Per file the status, blob ids and unified
    hunks, like git_commits.get limited to the item's path.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: CommitsGet.Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/diff"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, item: "ui/survey/calm-nps", base: View.ids().uiv},
        output: %{
          commit: GitSchemas.commit_example(),
          base: GitSchemas.sha2(),
          files: [],
          additions: 0,
          deletions: 0,
          truncated: false
        },
        note: "against a version"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, i} <- UiKit.get(pid, input.item),
         {:ok, base} <- rev(pid, i, input.base),
         {:ok, head} <- rev(pid, i, input.head) do
      get =
        struct(CommitsGet.Input, %{
          project_id: input.project_id,
          sha: head || "HEAD",
          base: base,
          path: i.path
        })

      CommitsGet.run(actor, get, opts)
    end
  end

  defp rev(_pid, _i, nil), do: {:ok, nil}

  defp rev(pid, i, "uiv_" <> _ = id) do
    case UiKit.version(pid, id) do
      {:ok, %{item_id: item_id, commit_sha: c}} when item_id == i.id -> {:ok, c}
      {:ok, _} -> {:error, Ket.Error.new(:invalid_input, "#{id} is a version of another item")}
      e -> e
    end
  end

  defp rev(_pid, _i, rev), do: {:ok, rev}
end

defmodule Ket.Ops.UiKit.Bindings do
  @moduledoc "Op `ui_kit.bindings` (19 §11.1, §14): an env's UI slots."
  alias Ket.Ops.Page
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitBindingsInput",
      type: :object,
      properties:
        Map.put(Page.input(), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitBindingsOutput",
      type: :object,
      properties: %{bindings: %Schema{type: :array, items: View.Binding}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ui_kit.bindings",
    summary: "List an environment's UI bindings",
    description: """
    The env's UI slots bound to custom items (consent_banner, feedback_widget, crash_dialog, survey and
    survey:<srv_…>, survey_kit and survey_kit:<srv_…>, in_app and in_app:<message key>): the item, its variants
    mapping and the version the env's deployed commit holds (null: the built-in UI shows). Unbound slots show Ket's
    built-in UI.
    """,
    permission: "ui:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ui-kit/bindings"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{env_id: View.ids().env},
        output: %{bindings: [View.binding_example()], next: nil},
        note: "one bound slot"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {bs, next}} <- UiKit.bindings(opts[:target].env_id, Page.opts(input)) do
      items = bs |> Enum.map(& &1.item_id) |> UiKit.items() |> Map.new(&{&1.id, &1})
      {:ok, %{bindings: Enum.map(bs, &View.render_binding(&1, items[&1.item_id])), next: next}}
    end
  end
end
