defmodule Ket.Ops.Git.ReposGet do
  @moduledoc "Op `git_repos.get` (03 §21): the project's repository and its settings."
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("GitReposGetInput", %{}))
  end

  use Ket.Op,
    name: "git_repos.get",
    summary: "Get the git repository",
    description: """
    The project's git repository (03 §21): default branch, protected branch globs, the branch limit, the current
    number of branches and the clone path (`git clone <public url>/<org>/<project>.git`, HTTP Basic with the login
    email and password or an API key with the git surface). The repository is created empty on first use.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Schemas.RepoInfo,
    http: {:get, "/api/v1/projects/:project_id/git"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{input: %{project_id: Schemas.ids().prj}, output: Schemas.repo_example(), note: "settings"}
    ]

  @impl true
  def run(_actor, _input, opts) do
    t = opts[:target]
    {:ok, Schemas.render_repo(GitDeploy.repo(t.project_id), t)}
  end
end

defmodule Ket.Ops.Git.RefsList do
  @moduledoc "Op `git_refs.list` (03 §18): the refs of the repository the caller may see."
  alias Ket.Git
  alias Ket.Ops.Git.Schemas
  alias Ket.Ops.Page
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRefsListInput",
        Map.put(Page.input(), :prefix, %Schema{
          type: :string,
          maxLength: 1024,
          description: "only refs starting with this, e.g. `refs/heads/` or `refs/tags/`"
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRefsListOutput",
      type: :object,
      properties: %{refs: %Schema{type: :array, items: Schemas.Ref}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "git_refs.list",
    summary: "List git refs",
    description: """
    Branches (`refs/heads/*`), tags (`refs/tags/*`) and Ket's `refs/ket/deployed/<env>` of the project's repository,
    by name, `limit` per page; the REST twin of `git ls-remote`. Env refs of environments the caller cannot read are
    left out. Filter with `prefix`.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/refs"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, prefix: "refs/heads/"},
        output: %{refs: [Schemas.ref_example()], next: nil},
        note: "branches"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    project = Schemas.project(t)
    refs = Git.visible_refs(actor, project, GitDeploy.repo(t.project_id))

    refs =
      if input.prefix,
        do: Enum.filter(refs, &String.starts_with?(&1.name, input.prefix)),
        else: refs

    with {:ok, {page, next}} <- Ket.Repo.Page.list(refs, & &1.name, input.limit, input.after),
         do: {:ok, %{refs: Enum.map(page, &Schemas.render_ref/1), next: next}}
  end
end

defmodule Ket.Ops.Git.Log do
  @moduledoc "Op `git.log` (03 §18): first-parent commit history."
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.Object
  alias Ket.Ops.Git.Schemas
  alias Ket.Ops.Page
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @scan 10_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitLogInput",
        Map.merge(Page.input(), %{
          ref: Schemas.rev(),
          path: %Schema{
            type: :string,
            maxLength: 4096,
            description:
              "only commits that changed this file or directory (vs. their first parent)"
          },
          until: %Schema{
            type: :string,
            maxLength: 1024,
            description:
              "stop at this revision (excluded), e.g. the base of a compare: the commits of `ref` not in `until`"
          },
          count: %Schema{
            type: :boolean,
            description: "also answer `total`: the number of matching commits from the start"
          }
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitLogOutput",
      type: :object,
      properties: %{
        commits: %Schema{type: :array, items: Schemas.Commit},
        next: Page.next(),
        total: %Schema{
          type: :integer,
          nullable: true,
          description: "with `count`: matching commits, at most 10,000"
        },
        total_capped: %Schema{type: :boolean, description: "the 10,000-commit scan ended first"}
      }
    })
  end

  use Ket.Op,
    name: "git.log",
    summary: "Commit history",
    description: """
    Commits reachable from `ref` (default `HEAD`) along first parents, newest first, `limit` per page (default 50);
    pass `next` as `after`. `path` keeps only commits that changed that file or directory compared with their first
    parent; `until` stops at a revision (the commits a compare head adds over its base). `count` adds `total`, the
    number of matching commits from the start (cached per commit). At most 10,000 commits are scanned per call.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/log"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, ref: "main", path: "scripts/welcome-mail"},
        output: %{commits: [Schemas.commit_example()], next: nil},
        note: "history of one script"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    repo = GitDeploy.repo(t.project_id)
    limit = min(input.limit || 50, 200)

    with {:ok, start} <- start(actor, t, repo, input),
         {:ok, stop} <- stop(actor, t, repo, input.until) do
      pid = t.project_id
      {commits, next} = scan(pid, start, stop, input.path, limit, @scan, [])

      out = %{
        commits: Enum.map(commits, fn {s, c} -> Schemas.render_commit(s, c) end),
        next: next
      }

      {:ok,
       if(input.count == true, do: Map.merge(out, total(pid, start, stop, input.path)), else: out)}
    end
  end

  defp total(pid, start, stop, path) do
    {total, capped} =
      Git.cached({:log_count, pid, start, stop, path}, fn ->
        count(pid, start, stop, path, @scan, 0)
      end)

    %{total: total, total_capped: capped}
  end

  defp stop(_actor, _t, _repo, nil), do: {:ok, nil}
  defp stop(actor, t, repo, rev), do: Schemas.resolve(actor, t, repo, rev)

  defp count(_pid, nil, _stop, _path, _left, n), do: {n, false}
  defp count(_pid, sha, sha, _path, _left, n), do: {n, false}
  defp count(_pid, _sha, _stop, _path, 0, n), do: {n, true}

  defp count(pid, sha, stop, path, left, n) do
    case Schemas.commit(pid, sha) do
      {:ok, c} ->
        parent = List.first(c.parents)
        n = if changed?(pid, c, parent, path), do: n + 1, else: n
        count(pid, parent, stop, path, left - 1, n)

      {:error, _} ->
        {n, false}
    end
  end

  # the cursor is the id of the next commit to look at
  defp start(_actor, _t, _repo, %{after: cursor}) when is_binary(cursor) do
    case Object.from_hex(cursor) do
      {:ok, sha} -> {:ok, sha}
      :error -> {:error, Error.new(:invalid_input, "bad cursor")}
    end
  end

  defp start(actor, t, repo, input), do: Schemas.resolve(actor, t, repo, input.ref)

  defp scan(_pid, nil, _stop, _path, _limit, _left, acc), do: {Enum.reverse(acc), nil}
  defp scan(_pid, sha, sha, _path, _limit, _left, acc), do: {Enum.reverse(acc), nil}
  defp scan(_pid, sha, _stop, _path, _limit, 0, acc), do: {Enum.reverse(acc), Object.hex(sha)}

  defp scan(_pid, sha, _stop, _path, limit, _left, acc) when length(acc) == limit,
    do: {Enum.reverse(acc), Object.hex(sha)}

  defp scan(pid, sha, stop, path, limit, left, acc) do
    case Schemas.commit(pid, sha) do
      {:ok, c} ->
        parent = List.first(c.parents)
        acc = if changed?(pid, c, parent, path), do: [{sha, c} | acc], else: acc
        scan(pid, parent, stop, path, limit, left - 1, acc)

      {:error, _} ->
        {Enum.reverse(acc), nil}
    end
  end

  defp changed?(_pid, _c, _parent, nil), do: true

  defp changed?(pid, c, parent, path) do
    mine = entry(pid, c.tree, path)

    theirs =
      case parent && Schemas.commit(pid, parent) do
        {:ok, p} -> entry(pid, p.tree, path)
        _ -> nil
      end

    mine != theirs
  end

  defp entry(pid, tree, path) do
    case Schemas.at_path(pid, tree, path) do
      {:ok, _mode, sha} -> sha
      {:error, _} -> nil
    end
  end
end

defmodule Ket.Ops.Git.TreesGet do
  @moduledoc "Op `git_trees.get` (03 §18): a directory listing at a revision."
  alias Ket.Error
  alias Ket.Git.{Object, Store}
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @max_entries 10_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitTreesGetInput", %{
        ref: Schemas.rev(),
        path: %Schema{type: :string, maxLength: 4096, description: "directory, default the root"},
        recursive: %Schema{
          type: :boolean,
          description: "list every file below `path` (at most 10,000 entries)"
        }
      })
    )
  end

  defmodule Entry do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitTreeEntry",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        path: %Schema{type: :string},
        mode: %Schema{
          type: :string,
          description: "`100644` file, `100755` executable, `120000` symlink, `40000` dir"
        },
        type: %Schema{type: :string, enum: ["blob", "tree", "commit"]},
        sha: %Schema{type: :string}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitTreesGetOutput",
      type: :object,
      properties: %{
        sha: %Schema{type: :string, description: "the tree"},
        commit: %Schema{type: :string},
        path: %Schema{type: :string},
        entries: %Schema{type: :array, items: Entry},
        truncated: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "git_trees.get",
    summary: "List a directory",
    description: """
    The entries of directory `path` (default the root) at `ref` (default `HEAD`): name, full path, mode, type and
    object id. `recursive: true` lists every file below it (at most 10,000; `truncated` says when more exist). Read
    a file with git_blobs.get.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/trees"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, ref: "main", path: "scripts"},
        output: %{
          sha: Schemas.sha2(),
          commit: Schemas.sha(),
          path: "scripts",
          entries: [
            %{
              name: "welcome-mail",
              path: "scripts/welcome-mail",
              mode: "40000",
              type: "tree",
              sha: Schemas.sha2()
            }
          ],
          truncated: false
        },
        note: "one level"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    repo = GitDeploy.repo(t.project_id)
    path = String.trim(input.path || "", "/")

    with {:ok, commit_sha} <- Schemas.resolve(actor, t, repo, input.ref),
         {:ok, c} <- Schemas.commit(t.project_id, commit_sha),
         {:ok, "40000", tree} <- dir(Schemas.at_path(t.project_id, c.tree, path), path) do
      {entries, truncated} = list(t.project_id, tree, path, input.recursive == true)

      {:ok,
       %{
         sha: Object.hex(tree),
         commit: Object.hex(commit_sha),
         path: path,
         entries: entries,
         truncated: truncated
       }}
    end
  end

  defp dir({:ok, "40000", _} = ok, _path), do: ok

  defp dir({:ok, _, _}, path),
    do: {:error, Error.new(:invalid_input, "#{inspect(path)} is a file")}

  defp dir(error, _path), do: error

  defp list(pid, tree, path, recursive) do
    {entries, left} = walk(pid, tree, path, recursive, @max_entries, [])
    {Enum.reverse(entries), left < 0}
  end

  defp walk(_pid, _tree, _path, _recursive, left, acc) when left < 0, do: {acc, left}

  defp walk(pid, tree, path, recursive, left, acc) do
    {:ok, :tree, body} = Store.body(pid, tree)
    {:ok, items} = Object.parse_tree(body)

    Enum.reduce(items, {acc, left}, fn {mode, name, sha}, {acc, left} ->
      full = if path == "", do: name, else: path <> "/" <> name

      cond do
        left <= 0 ->
          {acc, -1}

        recursive and mode == "40000" ->
          walk(pid, sha, full, true, left, acc)

        true ->
          type = Atom.to_string(Object.mode_type(mode))

          {[%{name: name, path: full, mode: mode, type: type, sha: Object.hex(sha)} | acc],
           left - 1}
      end
    end)
  end
end

defmodule Ket.Ops.Git.BlobsGet do
  @moduledoc "Op `git_blobs.get` (03 §18): a file's content at a revision."
  alias Ket.Error
  alias Ket.Git.{Object, Store}
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @max 5 * 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitBlobsGetInput", %{
        ref: Schemas.rev(),
        path: %Schema{type: :string, maxLength: 4096, description: "file path at `ref`"},
        sha: %Schema{type: :string, description: "a blob id instead of `ref` + `path`"}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitBlobsGetOutput",
      type: :object,
      properties: %{
        sha: %Schema{type: :string},
        path: %Schema{type: :string, nullable: true},
        size: %Schema{type: :integer},
        encoding: %Schema{type: :string, enum: ["utf-8", "base64"]},
        content: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "git_blobs.get",
    summary: "Read a file",
    description: """
    The content of the file at `path` in `ref` (default `HEAD`), or of blob `sha`. Text comes back as `utf-8`, binary
    content as `base64`. Files over 5 MiB are refused.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/blobs"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          ref: "main",
          path: "scripts/welcome-mail/index.ts"
        },
        output: %{
          sha: Schemas.sha2(),
          path: "scripts/welcome-mail/index.ts",
          size: 6,
          encoding: "utf-8",
          content: "hello\n"
        },
        note: "by path"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, sha} <- blob_sha(actor, t, input),
         {:ok, body} <- blob(t.project_id, sha) do
      {enc, content} =
        if String.valid?(body), do: {"utf-8", body}, else: {"base64", Base.encode64(body)}

      {:ok,
       %{
         sha: Object.hex(sha),
         path: input.path,
         size: byte_size(body),
         encoding: enc,
         content: content
       }}
    end
  end

  defp blob_sha(_actor, _t, %{sha: hex}) when is_binary(hex) do
    case Object.from_hex(hex) do
      {:ok, sha} -> {:ok, sha}
      :error -> {:error, Error.new(:invalid_input, "sha must be a 40-hex object id")}
    end
  end

  defp blob_sha(_actor, _t, %{path: nil}),
    do: {:error, Error.new(:invalid_input, "pass path or sha")}

  defp blob_sha(actor, t, input) do
    repo = GitDeploy.repo(t.project_id)

    with {:ok, commit_sha} <- Schemas.resolve(actor, t, repo, input.ref),
         {:ok, c} <- Schemas.commit(t.project_id, commit_sha),
         {:ok, mode, sha} <- Schemas.at_path(t.project_id, c.tree, input.path) do
      if mode == "40000",
        do: {:error, Error.new(:invalid_input, "#{inspect(input.path)} is a directory")},
        else: {:ok, sha}
    end
  end

  defp blob(pid, sha) do
    case Store.rows(pid, [sha]) do
      %{^sha => %{type: 3, size: size}} when size > @max ->
        {:error, Error.new(:invalid_input, "file of #{size} bytes over the 5 MiB limit")}

      %{^sha => %{type: 3}} ->
        {:ok, :blob, body} = Store.body(pid, sha)
        {:ok, body}

      _ ->
        {:error, Error.new(:not_found, "no blob #{Object.hex(sha)}")}
    end
  end
end
