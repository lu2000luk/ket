defmodule Ket.Ops.Git.RefsUpdate do
  @moduledoc """
  Op `git_refs.update`: moves refs to objects already in the repository, through `Ket.Git.Apply` (03 §21.4). `git
  push` runs it after storing the pack (`via: :push` in opts, `force: true`: the client decides forcing).
  """
  alias Ket.Error
  alias Ket.Git.Apply
  alias Ket.Ops.Git.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRefsUpdateInput",
        %{
          refs: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 1000,
            items: %Schema{
              type: :object,
              properties: %{
                name: %Schema{type: :string, maxLength: 1024, description: "full ref name"},
                old: %Schema{
                  type: :string,
                  description:
                    "expected current id; 40 zeros = must not exist; omitted = not checked"
                },
                new: %Schema{
                  type: :string,
                  nullable: true,
                  description: "target id; null or 40 zeros deletes"
                }
              },
              required: [:name, :new],
              additionalProperties: false
            }
          },
          atomic: %Schema{type: :boolean, description: "all refs or none (default false)"},
          force: %Schema{
            type: :boolean,
            description: "allow non-fast-forward updates of free branches"
          },
          options: %Schema{
            type: :object,
            description: "push options (`message`, `canary`), recorded in audit",
            properties: %{
              message: %Schema{type: :string, maxLength: 1000},
              canary: %Schema{type: :integer, minimum: 1, maximum: 100}
            },
            additionalProperties: false
          }
        },
        [:refs]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRefsUpdateOutput",
      type: :object,
      properties: %{refs: %Schema{type: :array, items: Schemas.RefResult}}
    })
  end

  use Ket.Op,
    name: "git_refs.update",
    summary: "Update git refs",
    description: """
    Creates, moves or deletes refs (`refs/heads/*`, `refs/tags/*`) to objects already in the repository, like a git
    push without a pack. Per ref: `old` (expected current id, 40 zeros = must not exist), `new` (null deletes).
    Non-fast-forward moves need `force` and never pass on protected branches; the default branch cannot be deleted;
    `env/*` branches and `refs/ket/*` are refused. Each ref answers `ok` or `ng` with a reason; `atomic` fails all
    refs together (409 with details.refs).
    """,
    permission: "scripts:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/git/refs"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          refs: [
            %{name: "refs/heads/feature/x", old: String.duplicate("0", 40), new: Schemas.sha()}
          ]
        },
        output: %{
          refs: [
            %{
              name: "refs/heads/feature/x",
              old: nil,
              new: Schemas.sha(),
              status: "ok",
              reason: nil
            }
          ]
        },
        note: "create a branch"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    apply_opts = [
      atomic: input.atomic == true,
      force: input.force == true,
      via: Keyword.get(opts, :via, :api)
    ]

    with {:ok, updates} <- updates(input.refs),
         {:ok, results} <-
           Apply.ref_update(actor, Schemas.project(opts[:target]), updates, apply_opts) do
      moved = for r <- results, r.status == "ok", do: Map.take(r, [:name, :old, :new])
      {:ok, %{refs: results}, %{refs: [nil, moved], options: [nil, input.options]}}
    end
  end

  defp updates(refs) do
    Enum.reduce_while(refs, {:ok, []}, fn r, {:ok, acc} ->
      with {:ok, old} <- old(field(r, :old)),
           {:ok, new} <- Schemas.hex_or_nil(field(r, :new)) do
        {:cont, {:ok, [%{name: field(r, :name), old: old, new: new} | acc]}}
      else
        {:error, %Error{}} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp old(nil), do: {:ok, :any}
  defp old(hex), do: Schemas.hex_or_nil(hex)

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end

defmodule Ket.Ops.Git.BranchesCreate do
  @moduledoc "Op `git_branches.create` (03 §18)."
  alias Ket.Git.{Apply, Store}
  alias Ket.Ops.Git.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitBranchesCreateInput",
        %{
          name: %Schema{
            type: :string,
            maxLength: 100,
            description: "branch name without `refs/heads/`"
          },
          from: Schemas.rev()
        },
        [:name]
      )
    )
  end

  use Ket.Op,
    name: "git_branches.create",
    summary: "Create a git branch",
    description: """
    Creates branch `name` at revision `from` (default `HEAD`). Names follow `git check-ref-format`, at most 100
    bytes; `env/` is reserved for environments. The repository holds at most `max_branches` branches (default 100).
    """,
    permission: "scripts:write",
    scope: :project,
    input: Input,
    output: Schemas.Ref,
    http: {:post, "/api/v1/projects/:project_id/git/branches"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, name: "feature/pricing", from: "main"},
        output: %{Schemas.ref_example() | name: "refs/heads/feature/pricing"},
        note: "branch off main"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    repo = Store.repo(t.project_id)
    name = "refs/heads/" <> input.name

    with {:ok, sha} <- Schemas.resolve(t, repo, input.from),
         {:ok, _} <-
           Schemas.single(
             Apply.ref_update(actor, Schemas.project(t), [%{name: name, old: nil, new: sha}])
           ) do
      {:ok, Schemas.render_ref(Store.ref(repo, name))}
    end
  end
end

defmodule Ket.Ops.Git.BranchesDelete do
  @moduledoc "Op `git_branches.delete` (03 §18)."
  alias Ket.Error
  alias Ket.Git.{Apply, Store}
  alias Ket.Ops.Git.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitBranchesDeleteInput",
        %{
          name: %Schema{
            type: :string,
            maxLength: 100,
            description: "branch name without `refs/heads/`"
          }
        },
        [:name]
      )
    )
  end

  use Ket.Op,
    name: "git_branches.delete",
    summary: "Delete a git branch",
    description: """
    Deletes branch `name`. The default branch, protected branches and `env/*` branches cannot be deleted. Its commits
    stay reachable from the ref log for 90 days before GC.
    """,
    permission: "scripts:write",
    scope: :project,
    input: Input,
    output: Schemas.Ref,
    http: {:delete, "/api/v1/projects/:project_id/git/branches/:name"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, name: "feature/pricing"},
        output: %{Schemas.ref_example() | name: "refs/heads/feature/pricing"},
        note: "the deleted ref"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    repo = Store.repo(t.project_id)
    name = "refs/heads/" <> input.name

    case Store.ref(repo, name) do
      nil ->
        {:error, Error.new(:not_found, "no branch #{inspect(input.name)}")}

      ref ->
        with {:ok, _} <-
               Schemas.single(
                 Apply.ref_update(actor, Schemas.project(t), [
                   %{name: name, old: ref.sha, new: nil}
                 ])
               ) do
          {:ok, Schemas.render_ref(ref), %{name: [name, nil]}}
        end
    end
  end
end

defmodule Ket.Ops.Git.SettingsUpdate do
  @moduledoc "Op `git_settings.update` (03 §18)."
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.Store
  alias Ket.Ops.Git.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitSettingsUpdateInput", %{
        protected: %Schema{
          type: :array,
          maxItems: 50,
          items: %Schema{type: :string, minLength: 1, maxLength: 100},
          description: "branch globs (`*` only) that refuse non-fast-forward pushes and deletes"
        },
        max_branches: %Schema{type: :integer, minimum: 1, maximum: 10_000},
        default_branch: %Schema{
          type: :string,
          maxLength: 100,
          description: "`HEAD` of clones (not `env/*`)"
        }
      })
    )
  end

  use Ket.Op,
    name: "git_settings.update",
    summary: "Update git settings",
    description: """
    Sets the repository's protected branch globs (`*` only, e.g. `main`, `release/*`: no force push, no delete), the
    branch limit `max_branches` (default 100) and the default branch (what `HEAD` and clones check out). Omitted
    fields keep their value.
    """,
    permission: "scripts:admin",
    scope: :project,
    input: Input,
    output: Schemas.RepoInfo,
    http: {:patch, "/api/v1/projects/:project_id/git/settings"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          protected: ["main", "release/*"],
          max_branches: 200
        },
        output: %{Schemas.repo_example() | protected: ["main", "release/*"], max_branches: 200},
        note: "protect main and release branches"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    repo = Store.repo(t.project_id)

    settings =
      repo.settings
      |> put(input.protected, "protected")
      |> put(input.max_branches, "max_branches")

    with :ok <- branch_name(input.default_branch),
         {:ok, updated} <-
           Store.update_repo(repo, %{
             settings: settings,
             default_branch: input.default_branch || repo.default_branch
           }) do
      changes = %{
        settings: [repo.settings, updated.settings],
        default_branch: [repo.default_branch, updated.default_branch]
      }

      {:ok, Schemas.render_repo(updated, t), changes}
    end
  end

  defp put(settings, nil, _key), do: settings
  defp put(settings, value, key), do: Map.put(settings, key, value)

  defp branch_name(nil), do: :ok

  defp branch_name(name) do
    if Git.valid_ref_name?("refs/heads/" <> name) and not String.starts_with?(name, "env/"),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "#{inspect(name)} is not a valid branch name")}
  end
end

defmodule Ket.Ops.Git.CommitsCreate do
  @moduledoc """
  Op `git_commits.create` (03 §18): a contents API. Files JSON → blobs, trees and a commit on a branch, then the
  same ref-update pipeline as a push.
  """
  alias Ket.Error
  alias Ket.Git.{Apply, Object, Store}
  alias Ket.Ops.Git.Schemas
  alias OpenApiSpex.Schema

  @max_files 1000
  @max_file 5 * 1024 * 1024
  @max_total 50 * 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitCommitsCreateInput",
        %{
          branch: %Schema{
            type: :string,
            maxLength: 100,
            description: "branch name; created when missing"
          },
          message: %Schema{type: :string, minLength: 1, maxLength: 65_536},
          files: %Schema{
            type: :array,
            maxItems: 1000,
            items: %Schema{
              type: :object,
              properties: %{
                path: %Schema{type: :string, minLength: 1, maxLength: 4096},
                content: %Schema{type: :string, description: "new content (omit with delete)"},
                encoding: %Schema{
                  type: :string,
                  enum: ["utf-8", "base64"],
                  description: "default utf-8"
                },
                mode: %Schema{
                  type: :string,
                  enum: ["100644", "100755", "120000"],
                  description: "default 100644"
                },
                delete: %Schema{type: :boolean, description: "remove this file (or directory)"}
              },
              required: [:path],
              additionalProperties: false
            }
          },
          parent: %Schema{
            type: :string,
            description:
              "expected head of the branch (40-hex); the commit fails with 409 when it moved"
          },
          from: Schemas.rev(),
          author: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string, maxLength: 200},
              email: %Schema{type: :string, maxLength: 320}
            },
            required: [:name, :email],
            additionalProperties: false
          }
        },
        [:branch, :message, :files]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitCommitsCreateOutput",
      type: :object,
      properties: %{
        branch: %Schema{type: :string},
        commit: Schemas.Commit
      }
    })
  end

  use Ket.Op,
    name: "git_commits.create",
    summary: "Commit files to a branch",
    description: """
    Writes files (`content` utf-8 or base64, optional `mode`) or removes them (`delete: true`) on `branch` as one
    commit; the REST alternative to a push. The parent is the branch head; pass `parent` to fail (409) if it moved.
    A missing branch is created from `from` (a revision; omitted = a root commit). Author defaults to the caller.
    `env/*` branches are refused until environment deploys through git exist.
    """,
    permission: "scripts:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/git/commits"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          branch: "main",
          message: "add welcome-mail\n",
          files: [%{path: "scripts/welcome-mail/index.ts", content: "export default {}\n"}]
        },
        output: %{branch: "refs/heads/main", commit: Schemas.commit_example()},
        note: "one file"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id
    repo = Store.repo(pid)
    name = "refs/heads/" <> input.branch
    head = Store.ref(repo, name)

    with {:ok, changes, blobs} <- changes(input.files),
         {:ok, parent} <- parent(t, repo, head, input),
         {:ok, base_tree} <- base_tree(pid, parent),
         {:ok, tree, trees} <- build(pid, base_tree, changes),
         {:ok, tree, trees} <- root(tree, trees),
         commit = commit_body(actor, input, tree, parent),
         {:ok, [sha]} <- write(pid, blobs ++ trees, commit),
         {:ok, _} <-
           Schemas.single(
             Apply.ref_update(actor, Schemas.project(t), [
               %{name: name, old: head && head.sha, new: sha}
             ])
           ) do
      {:ok, c} = Object.parse_commit(commit)

      {:ok, %{branch: name, commit: Schemas.render_commit(sha, c)},
       %{branch: [nil, name], commit: [nil, Object.hex(sha)]}}
    end
  end

  # path => {:put, mode, sha} | :delete, plus the blob objects to store
  defp changes(files) when length(files) > @max_files,
    do: {:error, Error.new(:invalid_input, "at most #{@max_files} files")}

  defp changes(files) do
    files
    |> Enum.reduce_while({:ok, %{}, [], 0}, fn f, {:ok, acc, blobs, total} ->
      path = String.trim(f.path, "/")

      case path_change(path, f, total) do
        {:ok, change, blob, total} ->
          {:cont, {:ok, Map.put(acc, path, change), List.wrap(blob) ++ blobs, total}}

        {:error, _} = e ->
          {:halt, e}
      end
    end)
    |> case do
      {:ok, acc, blobs, _} -> {:ok, acc, blobs}
      e -> e
    end
  end

  defp path_change(path, f, total) do
    with :ok <- valid_path(path),
         {:ok, change, blob} <- change(f) do
      total = total + if(blob, do: byte_size(elem(blob, 1)), else: 0)

      if total > @max_total,
        do: {:error, Error.new(:invalid_input, "files over 50 MiB in total")},
        else: {:ok, change, blob, total}
    end
  end

  defp change(%{delete: true}), do: {:ok, :delete, nil}

  defp change(%{content: content} = f) when is_binary(content) do
    with {:ok, body} <- decode(content, Map.get(f, :encoding)) do
      if byte_size(body) > @max_file,
        do: {:error, Error.new(:invalid_input, "#{f.path}: over 5 MiB")},
        else: {:ok, {:put, Map.get(f, :mode) || "100644", Object.sha(:blob, body)}, {:blob, body}}
    end
  end

  defp change(f),
    do: {:error, Error.new(:invalid_input, "#{f.path}: content or delete is required")}

  defp decode(content, "base64") do
    case Base.decode64(content) do
      {:ok, body} -> {:ok, body}
      :error -> {:error, Error.new(:invalid_input, "content is not base64")}
    end
  end

  defp decode(content, _), do: {:ok, content}

  defp valid_path(path) do
    segs = String.split(path, "/")

    if path != "" and
         Enum.all?(segs, fn s ->
           s not in ["", ".", ".."] and String.downcase(s) != ".git" and
             not String.contains?(s, <<0>>)
         end),
       do: :ok,
       else: {:error, Error.new(:invalid_input, "bad path #{inspect(path)}")}
  end

  defp parent(_t, _repo, head, %{parent: hex}) when is_binary(hex) do
    case Object.from_hex(hex) do
      {:ok, sha} when head != nil and head.sha == sha -> {:ok, sha}
      {:ok, _} -> {:error, Error.new(:conflict, "the branch moved: fetch its head and retry")}
      :error -> {:error, Error.new(:invalid_input, "parent must be a 40-hex commit id")}
    end
  end

  defp parent(_t, _repo, %{sha: sha}, _input), do: {:ok, sha}
  defp parent(_t, _repo, nil, %{from: nil}), do: {:ok, nil}
  defp parent(t, repo, nil, %{from: rev}), do: Schemas.resolve(t, repo, rev)

  defp base_tree(_pid, nil), do: {:ok, nil}

  defp base_tree(pid, parent) do
    with {:ok, c} <- Schemas.commit(pid, parent), do: {:ok, c.tree}
  end

  # the new tree for `changes` (paths relative to this tree) over `tree` (nil = empty); nil when it ends up empty
  defp build(pid, tree, changes) do
    {direct, nested} =
      Enum.split_with(changes, fn {path, _} -> not String.contains?(path, "/") end)

    entries =
      Enum.reduce(direct, entries(pid, tree), fn
        {name, :delete}, acc -> Map.delete(acc, name)
        {name, {:put, mode, sha}}, acc -> Map.put(acc, name, {mode, sha})
      end)

    nested
    |> Enum.group_by(fn {p, _} -> hd(String.split(p, "/", parts: 2)) end, fn {p, c} ->
      {p |> String.split("/", parts: 2) |> List.last(), c}
    end)
    |> Enum.reduce_while({:ok, entries, []}, fn {dir, sub}, {:ok, acc, objs} ->
      case subdir(pid, acc, dir, sub) do
        {:ok, acc, more} -> {:cont, {:ok, acc, more ++ objs}}
        e -> {:halt, e}
      end
    end)
    |> encode_dir()
  end

  defp entries(_pid, nil), do: %{}

  defp entries(pid, tree) do
    {:ok, :tree, body} = Store.body(pid, tree)
    {:ok, items} = Object.parse_tree(body)
    Map.new(items, fn {m, n, s} -> {n, {m, s}} end)
  end

  # applies `sub` (paths below `dir`) to the entry `dir` of `acc`
  defp subdir(pid, acc, dir, sub) do
    case Map.get(acc, dir) do
      {mode, _} when mode != "40000" ->
        if Enum.all?(sub, &(elem(&1, 1) == :delete)),
          do: {:ok, acc, []},
          else: {:error, Error.new(:invalid_input, "#{dir} is a file, not a directory")}

      current ->
        sub_tree = if match?({"40000", _}, current), do: elem(current, 1)

        case build(pid, sub_tree, Map.new(sub)) do
          {:ok, nil, more} -> {:ok, Map.delete(acc, dir), more}
          {:ok, sha, more} -> {:ok, Map.put(acc, dir, {"40000", sha}), more}
          e -> e
        end
    end
  end

  defp encode_dir({:ok, acc, _objs}) when map_size(acc) == 0, do: {:ok, nil, []}

  defp encode_dir({:ok, acc, objs}) do
    body = Object.encode_tree(for {n, {m, s}} <- acc, do: {m, n, s})
    {:ok, Object.sha(:tree, body), [{:tree, body} | objs]}
  end

  defp encode_dir(error), do: error

  # an empty root is the empty tree, which git does store
  defp root(nil, _trees), do: {:ok, Object.sha(:tree, ""), [{:tree, ""}]}
  defp root(tree, trees), do: {:ok, tree, trees}

  defp commit_body(actor, input, tree, parent) do
    now = System.os_time(:second)
    committer = Object.ident(actor_name(actor), actor_email(actor), now)

    author =
      case input.author do
        %{} = a ->
          Object.ident(Map.get(a, :name) || a["name"], Map.get(a, :email) || a["email"], now)

        nil ->
          committer
      end

    message =
      if String.ends_with?(input.message, "\n"), do: input.message, else: input.message <> "\n"

    Object.encode_commit(%{
      tree: tree,
      parents: List.wrap(parent),
      author: author,
      committer: committer,
      message: message
    })
  end

  defp actor_name(actor) do
    case actor.kind == :member && Ket.Tenancy.get_member(actor.id) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> actor.id || "ket"
    end
  end

  defp actor_email(actor) do
    case actor.kind == :member && Ket.Tenancy.get_member(actor.id) do
      %{email: email} when is_binary(email) -> email
      _ -> "#{actor.id || "ket"}@ket.invalid"
    end
  end

  defp write(pid, objects, commit) do
    with {:ok, _} <- Store.write(pid, objects),
         {:ok, [sha]} <- Store.write(pid, [{:commit, commit}]) do
      {:ok, [sha]}
    else
      {:error, _} -> {:error, Error.new(:internal, "object storage failed")}
    end
  end
end
