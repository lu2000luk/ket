defmodule Ket.Ops.Git.Browse do
  @moduledoc false
  # shared helpers of the repo-browser read Ops (08 §13, #173): directory entries, file lines and line diffs
  alias Ket.Git.{Object, Store}
  alias Ket.Ops.Git.Schemas

  @context 3

  @doc false
  # %{name => {mode, sha}} of a tree id (nil = the empty tree)
  def entries(_pid, nil), do: %{}

  def entries(pid, tree) do
    with {:ok, :tree, body} <- Store.body(pid, tree),
         {:ok, items} <- Object.parse_tree(body) do
      Map.new(items, fn {mode, name, sha} -> {name, {mode, sha}} end)
    else
      _ -> %{}
    end
  end

  @doc false
  # the directory tree at `path` under commit `c`, or nil (missing or not a directory)
  def dir_at(pid, c, path) do
    case Schemas.at_path(pid, c.tree, path) do
      {:ok, "40000", sha} -> sha
      _ -> nil
    end
  end

  @doc false
  # the blob id at `path` under commit `c`, or nil
  def blob_at(pid, c, path) do
    case Schemas.at_path(pid, c.tree, path) do
      {:ok, mode, sha} when mode not in ["40000", "160000"] -> sha
      _ -> nil
    end
  end

  @doc false
  def blob(pid, sha) do
    case Store.body(pid, sha) do
      {:ok, :blob, body} -> body
      _ -> nil
    end
  end

  @doc false
  # a text's lines without the final newline's empty tail
  def lines(""), do: []

  def lines(text) do
    ls = String.split(text, "\n")
    if List.last(ls) == "", do: Enum.drop(ls, -1), else: ls
  end

  defp tag(:eq, l, {acc, o, n}), do: {[{:eq, l, o, n} | acc], o + 1, n + 1}
  defp tag(:del, l, {acc, o, n}), do: {[{:del, l, o, n} | acc], o + 1, n}
  defp tag(:ins, l, {acc, o, n}), do: {[{:ins, l, o, n} | acc], o, n + 1}

  @doc false
  # unified hunks of a line diff with 3 lines of context: [%{old_start, old_lines, new_start, new_lines, lines}],
  # each line prefixed with " ", "-" or "+"; plus the added and deleted counts
  def hunks(xs, ys) do
    {tagged, _, _} =
      Enum.reduce(List.myers_difference(xs, ys), {[], 1, 1}, fn {k, ls}, state ->
        Enum.reduce(ls, state, &tag(k, &1, &2))
      end)

    tagged = tagged |> Enum.reverse() |> Enum.with_index()
    changed = for {{k, _, _, _}, i} <- tagged, k != :eq, do: i
    keep = MapSet.new(for i <- changed, j <- (i - @context)..(i + @context)//1, do: j)

    hunks =
      tagged
      |> Enum.filter(fn {_, i} -> MapSet.member?(keep, i) end)
      |> Enum.chunk_while(
        [],
        fn
          {l, i}, [{_, prev} | _] = acc when i != prev + 1 -> {:cont, Enum.reverse(acc), [{l, i}]}
          x, acc -> {:cont, [x | acc]}
        end,
        fn
          [] -> {:cont, []}
          acc -> {:cont, Enum.reverse(acc), []}
        end
      )
      |> Enum.map(fn [{{_, _, o, n}, _} | _] = hunk ->
        ls = Enum.map(hunk, &elem(&1, 0))
        old_lines = Enum.count(ls, &(elem(&1, 0) != :ins))
        new_lines = Enum.count(ls, &(elem(&1, 0) != :del))

        # like git, an empty side starts at the line before the change (0 for the top of the file)
        %{
          old_start: if(old_lines == 0, do: o - 1, else: o),
          new_start: if(new_lines == 0, do: n - 1, else: n),
          old_lines: old_lines,
          new_lines: new_lines,
          lines: Enum.map(ls, &prefix/1)
        }
      end)

    {hunks, Enum.count(tagged, &match?({{:ins, _, _, _}, _}, &1)),
     Enum.count(tagged, &match?({{:del, _, _, _}, _}, &1))}
  end

  defp prefix({:eq, l, _, _}), do: " " <> l
  defp prefix({:del, l, _, _}), do: "-" <> l
  defp prefix({:ins, l, _, _}), do: "+" <> l

  @doc false
  # %{current line index => parent line index} for the lines a diff keeps
  def kept(parent_lines, lines) do
    {map, _, _} =
      Enum.reduce(List.myers_difference(parent_lines, lines), {%{}, 0, 0}, fn
        {:eq, ls}, {m, i, j} ->
          n = length(ls)
          {Enum.reduce(0..(n - 1)//1, m, &Map.put(&2, j + &1, i + &1)), i + n, j + n}

        {:del, ls}, {m, i, j} ->
          {m, i + length(ls), j}

        {:ins, ls}, {m, i, j} ->
          {m, i, j + length(ls)}
      end)

    map
  end
end

defmodule Ket.Ops.Git.LastCommits do
  @moduledoc "Op `git_trees.last_commits` (08 §13): the last commit that changed each entry of a directory."
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.Object
  alias Ket.Ops.Git.{Browse, Schemas}
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @scan 2_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitTreesLastCommitsInput", %{
        ref: Schemas.rev(),
        path: %Schema{type: :string, maxLength: 4096, description: "directory, default the root"}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitTreesLastCommitsOutput",
      type: :object,
      properties: %{
        commit: %Schema{type: :string, description: "the resolved `ref`"},
        path: %Schema{type: :string},
        latest: %Schema{
          type: :string,
          nullable: true,
          description: "the last commit that changed the directory itself"
        },
        entries: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              commit: %Schema{
                type: :string,
                nullable: true,
                description: "null when not found within the scan limit"
              }
            }
          }
        },
        commits: %Schema{type: :array, items: Schemas.Commit, description: "the commits named"},
        truncated: %Schema{
          type: :boolean,
          description: "the 2,000-commit scan ended first"
        }
      }
    })
  end

  use Ket.Op,
    name: "git_trees.last_commits",
    summary: "Last commit per directory entry",
    description: """
    For each entry of directory `path` (default the root) at `ref` (default `HEAD`), the newest commit along first
    parents that changed it, like the commit column of a GitHub file list; `latest` is the newest commit that changed
    the directory at all. At most 2,000 commits are scanned (`truncated`; unattributed entries get `commit: null`).
    The commits named are in `commits`.
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/trees/last-commits"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, ref: "main", path: "scripts"},
        output: %{
          commit: Schemas.sha(),
          path: "scripts",
          latest: Schemas.sha(),
          entries: [%{name: "welcome-mail", commit: Schemas.sha()}],
          commits: [Schemas.commit_example()],
          truncated: false
        },
        note: "one directory"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id
    path = String.trim(input.path || "", "/")

    with {:ok, start} <- Schemas.resolve(actor, t, GitDeploy.repo(pid), input.ref),
         {:ok, c} <- Schemas.commit(pid, start),
         tree when not is_nil(tree) <- Browse.dir_at(pid, c, path) do
      # a commit's history never changes: one scan per (commit, directory) and node
      {:ok,
       Git.cached({:last_commits, pid, start, path}, fn -> scan(pid, path, start, c, tree) end)}
    else
      nil -> {:error, Error.new(:not_found, "no directory #{inspect(path)}")}
      error -> error
    end
  end

  defp scan(pid, path, start, c, tree) do
    pending = Map.new(Browse.entries(pid, tree), fn {name, {_, sha}} -> {name, sha} end)

    st =
      walk(
        pid,
        path,
        start,
        c,
        tree,
        %{pending: pending, found: %{}, commits: %{}, latest: nil},
        @scan
      )

    %{
      commit: Object.hex(start),
      path: path,
      latest: st.latest && Object.hex(st.latest),
      entries:
        pending
        |> Map.keys()
        |> Enum.sort()
        |> Enum.map(fn name -> %{name: name, commit: hex_or_nil(st.found[name])} end),
      commits:
        st.commits
        |> Enum.sort_by(fn {_, c} -> -c.time end)
        |> Enum.map(fn {s, c} -> Schemas.render_commit(s, c) end),
      truncated: map_size(st.pending) > 0
    }
  end

  defp hex_or_nil(nil), do: nil
  defp hex_or_nil(sha), do: Object.hex(sha)

  defp walk(_pid, _path, _sha, _c, _tree, %{pending: p} = st, _left) when map_size(p) == 0, do: st
  defp walk(_pid, _path, _sha, _c, _tree, st, 0), do: st

  defp walk(pid, path, sha, c, tree, st, left) do
    {parent, pc} =
      with p when not is_nil(p) <- List.first(c.parents),
           {:ok, pc} <- Schemas.commit(pid, p),
           do: {p, pc},
           else: (_ -> {nil, nil})

    ptree = pc && Browse.dir_at(pid, pc, path)

    if parent && ptree == tree do
      walk(pid, path, parent, pc, ptree, st, left - 1)
    else
      theirs = Browse.entries(pid, ptree)

      {done, still} =
        Enum.split_with(st.pending, fn {name, s} -> not match?({_, ^s}, theirs[name]) end)

      st = %{
        st
        | pending: Map.new(still),
          found: Enum.reduce(done, st.found, fn {n, _}, f -> Map.put(f, n, sha) end),
          commits:
            if(done == [] and st.latest, do: st.commits, else: Map.put(st.commits, sha, c)),
          latest: st.latest || sha
      }

      if parent, do: walk(pid, path, parent, pc, ptree, st, left - 1), else: st
    end
  end
end

defmodule Ket.Ops.Git.Blame do
  @moduledoc "Op `git.blame` (08 §13): the commit that last changed each line of a file."
  alias Ket.Error
  alias Ket.Git.Object
  alias Ket.Ops.Git.{Browse, Schemas}
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @scan 1_000
  @max_lines 10_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitBlameInput",
        %{
          ref: Schemas.rev(),
          path: %Schema{type: :string, maxLength: 4096, description: "file path at `ref`"}
        },
        [:path]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitBlameOutput",
      type: :object,
      properties: %{
        commit: %Schema{type: :string, description: "the resolved `ref`"},
        path: %Schema{type: :string},
        lines: %Schema{type: :integer},
        ranges: %Schema{
          type: :array,
          description: "consecutive lines last changed by one commit, in file order",
          items: %Schema{
            type: :object,
            properties: %{
              start: %Schema{type: :integer, description: "first line, 1-based"},
              count: %Schema{type: :integer},
              commit: %Schema{type: :string}
            }
          }
        },
        commits: %Schema{type: :array, items: Schemas.Commit},
        truncated: %Schema{
          type: :boolean,
          description:
            "the 1,000-commit scan ended first; the rest is blamed on the oldest commit scanned"
        }
      }
    })
  end

  use Ket.Op,
    name: "git.blame",
    summary: "Blame a file",
    description: """
    `git blame` of the text file `path` at `ref` (default `HEAD`) along first parents: `ranges` of consecutive lines
    with the commit that last changed them, and those commits in `commits`. Files over 10,000 lines or binary are
    refused; at most 1,000 commits are scanned (`truncated`).
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/blame"},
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
          commit: Schemas.sha(),
          path: "scripts/welcome-mail/index.ts",
          lines: 2,
          ranges: [%{start: 1, count: 2, commit: Schemas.sha()}],
          commits: [Schemas.commit_example()],
          truncated: false
        },
        note: "one commit"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id
    path = String.trim(input.path, "/")

    with {:ok, start} <- Schemas.resolve(actor, t, GitDeploy.repo(pid), input.ref),
         {:ok, c} <- Schemas.commit(pid, start),
         {:ok, blob, ls} <- text(pid, c, path) do
      pending = for {_, i} <- Enum.with_index(ls), do: {i, i}

      {owner, commits, truncated} =
        walk(pid, path, {start, c, blob, ls}, pending, %{owner: %{}, commits: %{}}, @scan)

      ranges =
        0..(length(ls) - 1)//1
        |> Enum.map(&owner[&1])
        |> Enum.chunk_by(& &1)
        |> Enum.map_reduce(1, fn run, at ->
          {%{start: at, count: length(run), commit: Object.hex(hd(run))}, at + length(run)}
        end)
        |> elem(0)

      {:ok,
       %{
         commit: Object.hex(start),
         path: path,
         lines: length(ls),
         ranges: ranges,
         commits:
           commits
           |> Enum.sort_by(fn {_, c} -> -c.time end)
           |> Enum.map(fn {s, c} -> Schemas.render_commit(s, c) end),
         truncated: truncated
       }}
    end
  end

  defp text(pid, c, path) do
    with sha when not is_nil(sha) <- Browse.blob_at(pid, c, path),
         body when is_binary(body) <- Browse.blob(pid, sha) do
      ls = Browse.lines(body)

      cond do
        not String.valid?(body) ->
          {:error, Error.new(:invalid_input, "#{inspect(path)} is binary")}

        length(ls) > @max_lines ->
          {:error, Error.new(:invalid_input, "#{inspect(path)} has over #{@max_lines} lines")}

        true ->
          {:ok, sha, ls}
      end
    else
      _ -> {:error, Error.new(:not_found, "no file #{inspect(path)}")}
    end
  end

  # at: {sha, commit, blob id, lines}; pending: [{original line, line in this version}]; st: owner (original line =>
  # commit) and commits named
  defp walk(_pid, _path, _at, [], st, _left), do: {st.owner, st.commits, false}

  defp walk(_pid, _path, at, pending, st, 0) do
    st = mine(st, at, pending)
    {st.owner, st.commits, true}
  end

  defp walk(pid, path, {_sha, c, blob, ls} = at, pending, st, left) do
    parent = parent(pid, c)
    pblob = parent && Browse.blob_at(pid, elem(parent, 1), path)
    pbody = pblob && pblob != blob && Browse.blob(pid, pblob)

    cond do
      pblob == blob ->
        {p, pc} = parent
        walk(pid, path, {p, pc, blob, ls}, pending, st, left - 1)

      # added here, or the parent's version is binary: every pending line is this commit's
      not is_binary(pbody) or not String.valid?(pbody) ->
        st = mine(st, at, pending)
        {st.owner, st.commits, false}

      true ->
        pls = Browse.lines(pbody)
        kept = Browse.kept(pls, ls)
        {stay, changed} = Enum.split_with(pending, fn {_, cur} -> Map.has_key?(kept, cur) end)
        st = if changed == [], do: st, else: mine(st, at, changed)
        {p, pc} = parent
        stay = Enum.map(stay, fn {o, cur} -> {o, kept[cur]} end)
        walk(pid, path, {p, pc, pblob, pls}, stay, st, left - 1)
    end
  end

  defp parent(pid, c) do
    with p when not is_nil(p) <- List.first(c.parents),
         {:ok, pc} <- Schemas.commit(pid, p),
         do: {p, pc},
         else: (_ -> nil)
  end

  defp mine(st, {sha, c, _, _}, lines) do
    %{
      owner: Enum.reduce(lines, st.owner, fn {o, _}, m -> Map.put(m, o, sha) end),
      commits: Map.put(st.commits, sha, c)
    }
  end
end

defmodule Ket.Ops.Git.CommitsGet do
  @moduledoc "Op `git_commits.get` (08 §13): one commit and its diff."
  alias Ket.Git.Object
  alias Ket.Ops.Git.{Browse, Schemas}
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  @max_files 300
  @max_patch_bytes 1024 * 1024
  @max_patch_lines 10_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitCommitsGetInput",
        %{
          sha: %Schema{
            type: :string,
            maxLength: 1024,
            description: "a commit id (or any revision `ref` takes elsewhere)"
          },
          base: %Schema{
            type: :string,
            maxLength: 1024,
            description: "compare against this revision instead of the first parent"
          },
          path: %Schema{
            type: :string,
            maxLength: 4096,
            description: "only files at or below this path"
          }
        },
        [:sha]
      )
    )
  end

  defmodule DiffFile do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitDiffFile",
      type: :object,
      properties: %{
        path: %Schema{type: :string},
        status: %Schema{type: :string, enum: ["added", "removed", "modified"]},
        old_mode: %Schema{type: :string, nullable: true},
        new_mode: %Schema{type: :string, nullable: true},
        old_sha: %Schema{type: :string, nullable: true},
        new_sha: %Schema{type: :string, nullable: true},
        binary: %Schema{type: :boolean},
        additions: %Schema{type: :integer},
        deletions: %Schema{type: :integer},
        too_large: %Schema{type: :boolean, description: "over 1 MiB or 10,000 lines: no hunks"},
        hunks: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              old_start: %Schema{type: :integer},
              old_lines: %Schema{type: :integer},
              new_start: %Schema{type: :integer},
              new_lines: %Schema{type: :integer},
              lines: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "each prefixed with a space, `-` or `+`"
              }
            }
          }
        }
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitCommitsGetOutput",
      type: :object,
      properties: %{
        commit: Schemas.Commit,
        base: %Schema{
          type: :string,
          nullable: true,
          description: "what it is compared with (null: a root commit)"
        },
        files: %Schema{type: :array, items: DiffFile},
        additions: %Schema{type: :integer},
        deletions: %Schema{type: :integer},
        truncated: %Schema{type: :boolean, description: "over 300 changed files"}
      }
    })
  end

  use Ket.Op,
    name: "git_commits.get",
    summary: "Get a commit with its diff",
    description: """
    Commit `sha` (any revision) and what it changed compared with its first parent, or with `base` (a compare view):
    per file the status, modes, blob ids and unified hunks (3 lines of context, like `git show`), and the added and
    deleted line counts. Binary files and files over 1 MiB or 10,000 lines have no hunks. `path` keeps only that file
    or directory. At most 300 files are listed (`truncated`).
    """,
    permission: "scripts:read",
    resource_key: {:branch, :list},
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/commits/:sha"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, sha: Schemas.sha()},
        output: %{
          commit: Schemas.commit_example(),
          base: nil,
          files: [
            %{
              path: "scripts/welcome-mail/index.ts",
              status: "added",
              old_mode: nil,
              new_mode: "100644",
              old_sha: nil,
              new_sha: Schemas.sha2(),
              binary: false,
              additions: 1,
              deletions: 0,
              too_large: false,
              hunks: [
                %{old_start: 0, old_lines: 0, new_start: 1, new_lines: 1, lines: ["+hello"]}
              ]
            }
          ],
          additions: 1,
          deletions: 0,
          truncated: false
        },
        note: "a root commit"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id
    repo = GitDeploy.repo(pid)
    prefix = String.trim(input.path || "", "/")

    with {:ok, sha} <- Schemas.resolve(actor, t, repo, input.sha),
         {:ok, c} <- Schemas.commit(pid, sha),
         {:ok, base} <- base(actor, t, repo, c, input.base),
         {:ok, bc} <- base_commit(pid, base) do
      changes = pid |> diff(bc && bc.tree, c.tree, "", prefix, []) |> Enum.reverse()
      files = changes |> Enum.take(@max_files) |> Enum.map(&file(pid, &1))

      {:ok,
       %{
         commit: Schemas.render_commit(sha, c),
         base: base && Object.hex(base),
         files: files,
         additions: Enum.sum_by(files, & &1.additions),
         deletions: Enum.sum_by(files, & &1.deletions),
         truncated: length(changes) > @max_files
       }}
    end
  end

  defp under?(_p, ""), do: true
  defp under?(p, prefix), do: p == prefix or String.starts_with?(p, prefix <> "/")

  defp base(_actor, _t, _repo, c, nil), do: {:ok, List.first(c.parents)}

  defp base(actor, t, repo, _c, rev), do: Schemas.resolve(actor, t, repo, rev)

  defp base_commit(_pid, nil), do: {:ok, nil}
  defp base_commit(pid, sha), do: Schemas.commit(pid, sha)

  # [{path, {mode, sha} | nil, {mode, sha} | nil}] in reverse path order, directories expanded; only paths under
  # `want` (subtrees off it are never read), stopping after @max_files + 1 so `truncated` is exact
  defp diff(_pid, a, b, _prefix, _want, acc) when length(acc) > @max_files or a == b, do: acc

  defp diff(pid, a, b, prefix, want, acc) do
    ea = Browse.entries(pid, a)
    eb = Browse.entries(pid, b)

    (Map.keys(ea) ++ Map.keys(eb))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce(acc, fn name, acc ->
      path = if prefix == "", do: name, else: prefix <> "/" <> name
      diff_entry(pid, ea[name], eb[name], path, want, acc)
    end)
  end

  defp diff_entry(_pid, x, x, _path, _want, acc), do: acc

  defp diff_entry(pid, x, y, path, want, acc) do
    if under?(path, want) or under?(want, path) do
      acc =
        if subtree(x) || subtree(y),
          do: diff(pid, subtree(x), subtree(y), path, want, acc),
          else: acc

      if (blob_entry(x) || blob_entry(y)) && under?(path, want),
        do: [{path, blob_entry(x), blob_entry(y)} | acc],
        else: acc
    else
      acc
    end
  end

  defp subtree({"40000", s}), do: s
  defp subtree(_), do: nil

  defp blob_entry({"40000", _}), do: nil
  defp blob_entry(other), do: other

  defp file(pid, {path, x, y}) do
    {xb, yb} = {body(pid, x), body(pid, y)}
    binary = not (String.valid?(xb) and String.valid?(yb))
    {too_large, hunks, adds, dels} = patch(binary, xb, yb)

    %{
      path: path,
      status: status(x, y),
      old_mode: mode(x),
      new_mode: mode(y),
      old_sha: sha(x),
      new_sha: sha(y),
      binary: binary,
      additions: adds,
      deletions: dels,
      too_large: too_large,
      hunks: hunks
    }
  end

  defp patch(true, _xb, _yb), do: {false, [], 0, 0}

  defp patch(false, xb, yb) do
    if byte_size(xb) + byte_size(yb) > @max_patch_bytes do
      {true, [], 0, 0}
    else
      {xs, ys} = {Browse.lines(xb), Browse.lines(yb)}

      if length(xs) + length(ys) > @max_patch_lines do
        {true, [], 0, 0}
      else
        {hunks, adds, dels} = Browse.hunks(xs, ys)
        {false, hunks, adds, dels}
      end
    end
  end

  defp status(nil, _y), do: "added"
  defp status(_x, nil), do: "removed"
  defp status(_x, _y), do: "modified"

  defp mode(nil), do: nil
  defp mode({mode, _sha}), do: mode

  defp sha(nil), do: nil
  defp sha({_mode, sha}), do: Object.hex(sha)

  # submodules (`160000`) have no blob here
  defp body(_pid, nil), do: ""
  defp body(_pid, {"160000", sha}), do: "Subproject commit #{Object.hex(sha)}\n"
  defp body(pid, {_mode, sha}), do: Browse.blob(pid, sha) || ""
end
