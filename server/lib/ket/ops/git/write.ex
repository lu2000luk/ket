defmodule Ket.Ops.Git.RefsUpdate do
  @moduledoc """
  Op `git_refs.update`: moves refs to objects already in the repository, through `Ket.Git.Apply` (03 §21.4). `git
  push` runs it after storing the pack (`via: :push` in opts, `force: true`: the client decides forcing). Before the
  transaction it builds the script directories of the new commits (`Ket.Scripts.GitDeploy.prebuild/3`); deploy
  effects come from `Ket.Scripts.GitDeploy`.
  """
  alias Ket.Error
  alias Ket.Git.Apply
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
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
      properties: %{
        refs: %Schema{type: :array, items: Schemas.RefResult},
        messages: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "build progress: `building scripts/<slug> ... ok | failed: <diagnostic>`"
        }
      }
    })
  end

  use Ket.Op,
    name: "git_refs.update",
    summary: "Update git refs",
    description: """
    Creates, moves or deletes refs (`refs/heads/*`, `refs/tags/*`) to objects already in the repository, like a git
    push without a pack. Per ref: `old` (expected current id, 40 zeros = must not exist), `new` (null deletes).
    Changed `scripts/<slug>/` dirs are built first (deduped by tree; a failed build answers ng). Moving
    `env/<env>` (fast-forward only) deploys the diff to that env, or writes a pending deploy request when the env
    needs approval or the caller lacks scripts:deploy or scripts:grant. Non-fast-forward moves need `force`, never
    on protected branches; the default branch and env branches cannot be deleted; `refs/ket/*` is refused. Each ref
    answers ok or ng with a reason and messages; `atomic` fails all refs together (409 with details.refs). With a
    forge as primary repository (git_source.get) every ref answers `primary is <url>`: push there.
    """,
    permission: "scripts:write",
    resource_key: {:branch, :list},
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
              reason: nil,
              messages: [],
              deploy_request_id: nil
            }
          ],
          messages: ["building scripts/welcome-mail ... ok"]
        },
        note: "create a branch"
      },
      %{
        input: %{
          project_id: Schemas.ids().prj,
          refs: [%{name: "refs/heads/env/production", old: Schemas.sha2(), new: Schemas.sha()}],
          options: %{canary: 10}
        },
        output: %{
          refs: [
            %{
              name: "refs/heads/env/production",
              old: Schemas.sha2(),
              new: Schemas.sha(),
              status: "ok",
              reason: nil,
              messages: ["deployed scripts/welcome-mail in production (canary 10 %)"],
              deploy_request_id: nil
            }
          ],
          messages: []
        },
        note: "deploy to production as a 10 % canary"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    shas =
      for r <- input.refs,
          {:ok, sha} <- [Schemas.hex_or_nil(field(r, :new))],
          sha != nil,
          do: sha

    # `Ket.Git.Apply` refuses them all when the primary repository is on a forge
    shas = if GitDeploy.repo(opts[:target].project_id).forge_url, do: [], else: shas

    {:ok,
     Keyword.put(opts, :built, GitDeploy.prebuild(actor, Schemas.project(opts[:target]), shas))}
  end

  @impl true
  def run(actor, input, opts) do
    apply_opts = [
      atomic: input.atomic == true,
      force: input.force == true,
      via: Keyword.get(opts, :via, :api),
      effects: GitDeploy,
      options: input.options
    ]

    # env refs of new environments exist before the update
    _ = GitDeploy.repo(opts[:target].project_id)

    with {:ok, updates} <- updates(input.refs),
         {:ok, results} <-
           Apply.ref_update(actor, Schemas.project(opts[:target]), updates, apply_opts) do
      moved = for r <- results, r.status == "ok", do: Map.take(r, [:name, :old, :new])

      {:ok, %{refs: results, messages: opts[:built] || []},
       %{refs: [nil, moved], options: [nil, input.options]}}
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
  @moduledoc "Op `git_branches.create` (03 §18; on the project's forge first, 14 §7.3)."
  alias Ket.{Error, GitSource}
  alias Ket.Git.{Apply, Object, Store}
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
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
    Script directories of the commit are built first (deduped by tree); a failed build refuses the branch. When the
    primary repository is on a forge the branch is created there first (`forge`).
    """,
    permission: "scripts:write",
    resource_key: {:branch, :list},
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
  def prepare(actor, input, opts) do
    t = opts[:target]

    with {:ok, sha} <- Schemas.resolve(actor, t, GitDeploy.repo(t.project_id), input.from),
         {:ok, f} <- forward(actor, input, t, sha) do
      if f == nil, do: GitDeploy.prebuild(actor, Schemas.project(t), [sha])
      {:ok, Keyword.put(opts, :forward, f)}
    end
  end

  defp forward(actor, input, t, sha) do
    opts = [message: "create branch #{input.name}", create: true, bare: true]

    GitSource.write(actor, Schemas.project(t), input.name, opts, fn
      nil ->
        {:ok, sha}

      head ->
        {:error, Error.new(:conflict, "the branch already exists", %{head: Object.hex(head)})}
    end)
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    repo = GitDeploy.repo(t.project_id)
    name = "refs/heads/" <> input.name

    with {:ok, sha} <- Schemas.resolve(actor, t, repo, input.from),
         {:ok, f} <- Schemas.forwarded(opts, fn -> forward(actor, input, t, sha) end),
         {:ok, _} <- move(actor, t, f, %{name: name, old: nil, new: sha}) do
      out = Schemas.render_ref(Store.ref(repo, name))
      changes = Schemas.forge_changes(%{name: [nil, name], from: [nil, input.from]}, f)
      {:ok, Map.put(out, :forge, Schemas.render_forge(f)), changes}
    end
  end

  defp move(actor, t, nil, update),
    do: Schemas.single(Apply.ref_update(actor, Schemas.project(t), [update], effects: GitDeploy))

  defp move(actor, t, f, _update),
    do: GitSource.land(actor, Schemas.project(t), f, effects: GitDeploy)
end

defmodule Ket.Ops.Git.BranchesDelete do
  @moduledoc "Op `git_branches.delete` (03 §18; on the project's forge first, 14 §7.3)."
  alias Ket.{Error, GitSource}
  alias Ket.Git.{Apply, Store}
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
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
    stay reachable from the ref log for 90 days before GC. When the primary repository is on a forge the branch is
    deleted there first (`forge`).
    """,
    permission: "scripts:write",
    resource_key: {:branch, :list},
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
  def prepare(actor, input, opts) do
    with {:ok, _ref} <- ref(opts[:target], input),
         {:ok, f} <- forward(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :forward, f)}
  end

  defp ref(t, input) do
    case Store.ref(GitDeploy.repo(t.project_id), "refs/heads/" <> input.name) do
      nil -> {:error, Error.new(:not_found, "no branch #{inspect(input.name)}")}
      ref -> {:ok, ref}
    end
  end

  defp forward(actor, input, t), do: GitSource.delete(actor, Schemas.project(t), input.name)

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, ref} <- ref(t, input),
         {:ok, f} <- Schemas.forwarded(opts, fn -> forward(actor, input, t) end),
         {:ok, _} <- delete(actor, t, f, ref) do
      out = Map.put(Schemas.render_ref(ref), :forge, Schemas.render_forge(f))
      {:ok, out, %{name: [ref.name, nil]}}
    end
  end

  defp delete(actor, t, nil, ref) do
    Schemas.single(
      Apply.ref_update(
        actor,
        Schemas.project(t),
        [%{name: ref.name, old: ref.sha, new: nil}],
        effects: GitDeploy
      )
    )
  end

  defp delete(actor, t, f, _ref),
    do: GitSource.land(actor, Schemas.project(t), f, effects: GitDeploy)
end

defmodule Ket.Ops.Git.SettingsUpdate do
  @moduledoc "Op `git_settings.update` (03 §18)."
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.Store
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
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
    repo = GitDeploy.repo(t.project_id)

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
  same ref-update pipeline as a push. With a forge as primary repository (`Ket.GitSource`) the commit is made on the
  forge's head and sent there first (14 §7.3, §7.4).
  """
  alias Ket.{Error, GitSource}
  alias Ket.Git.{Apply, Object, Store}
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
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
                delete: %Schema{type: :boolean, description: "remove this file (or directory)"},
                from_path: %Schema{
                  type: :string,
                  minLength: 1,
                  maxLength: 4096,
                  description:
                    "rename or move: the entry's current path; without `content` the file or directory moves unchanged"
                }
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
          create: %Schema{
            type: :boolean,
            description: "the branch must not exist yet (409 when it does)"
          },
          rebase: %Schema{
            type: :boolean,
            description:
              "with `parent`: when the branch moved but none of the changed paths differ between `parent` and the head, commit on the head instead of failing (same as on_conflict rebase)"
          },
          on_conflict: %Schema{
            type: :string,
            enum: ["fail", "rebase", "branch"],
            description:
              "with `parent`, when the branch moved: fail (default), rebase (see `rebase`), or, with a forge as primary repository, branch: push the commit on `parent` as a new branch and open a pull request"
          },
          canary: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 100,
            description:
              "on an env branch: deploy the changes as a canary of this percent (like `-o ket.canary`)"
          },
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
        commit: Schemas.Commit,
        messages: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "builds, deploys, or where the deploy request waits"
        },
        deploy_request_id: %Schema{type: :string, nullable: true},
        forge: Schemas.Forge
      }
    })
  end

  use Ket.Op,
    name: "git_commits.create",
    summary: "Commit files to a branch",
    description: """
    Writes files (`content` utf-8 or base64, optional `mode`), removes them (`delete: true`) or renames them
    (`from_path`) on `branch` as one commit; the REST alternative to a push. The parent is the branch head; pass
    `parent` to fail (409 `stale_base`, details `head`, `conflicts`) if it moved, plus `rebase` to commit on the new
    head when the changed paths are untouched there. A missing branch is created from `from` (a revision; omitted = a
    root commit); `create` refuses an existing one. Author defaults to the caller.
    Changed `scripts/<slug>/` dirs are built first (a failed build refuses the commit). On `env/<env>` the commit is
    a deploy (`canary` for a canary), or a pending deploy request when the env needs approval or the caller lacks
    scripts:deploy or scripts:grant; env branches are never created here. With a forge as primary repository the
    commit goes there first; on a protected branch it becomes a pull request (`forge.pull_request`) instead.
    """,
    permission: "scripts:write",
    resource_key: {:branch, :list},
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
        output: %{
          branch: "refs/heads/main",
          commit: Schemas.commit_example(),
          messages: ["building scripts/welcome-mail ... ok"],
          deploy_request_id: nil
        },
        note: "one file"
      },
      %{
        input: %{
          project_id: Schemas.ids().prj,
          branch: "main",
          message: "add welcome-mail\n",
          files: [%{path: "scripts/welcome-mail/index.ts", content: "export default {}\n"}],
          parent: Schemas.sha2(),
          on_conflict: "branch"
        },
        output: %{
          branch: "refs/heads/main",
          commit: Schemas.commit_example(),
          messages: ["main was not changed: https://github.com/acme/app/pull/42 holds the change"],
          deploy_request_id: nil,
          forge: %{
            repository: "acme/app",
            branch: "ket/ada/3b18e512db",
            sha: Schemas.sha(),
            url: "https://github.com/acme/app/commit/" <> Schemas.sha(),
            pull_request: %{
              id: "fpr_01h455vb4pex5vsknk084sn02q",
              number: 42,
              url: "https://github.com/acme/app/pull/42",
              source_branch: "ket/ada/3b18e512db",
              target_branch: "main"
            }
          }
        },
        note: "main moved on the project's GitHub repository: the change is a pull request"
      }
    ]

  # the commit is written and its script dirs built before the transaction; `run/3` moves the branch
  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with {:ok, made} <- made(actor, input, t) do
      built =
        if made.forge,
          do: made.forge.messages,
          else: GitDeploy.prebuild(actor, Schemas.project(t), [made.sha])

      {:ok, Keyword.put(opts, :made, Map.put(made, :built, built))}
    end
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, made} <- if(opts[:made], do: {:ok, opts[:made]}, else: made(actor, input, t)),
         {:ok, r} <- move(actor, t, made, options(input)),
         {:ok, c} <- Schemas.commit(t.project_id, made.sha) do
      {:ok,
       %{
         branch: made.name,
         commit: Schemas.render_commit(made.sha, c),
         messages: Map.get(made, :built, []) ++ r.messages,
         deploy_request_id: r.deploy_request_id,
         forge: Schemas.render_forge(made.forge)
       },
       Schemas.forge_changes(
         %{branch: [nil, made.name], commit: [nil, Object.hex(made.sha)]},
         made.forge
       )}
    end
  end

  defp options(input), do: %{message: input.message, canary: input.canary}

  # a pull request holds the change: no branch of Ket's moves
  defp move(_actor, _t, %{forge: %{pull_request: %{}}}, _options),
    do: {:ok, %{messages: [], deploy_request_id: nil}}

  defp move(actor, t, %{forge: nil} = made, options) do
    Schemas.single(
      Apply.ref_update(
        actor,
        Schemas.project(t),
        [%{name: made.name, old: made.head, new: made.sha}],
        effects: GitDeploy,
        options: options
      )
    )
  end

  defp move(actor, t, made, options),
    do:
      GitSource.land(actor, Schemas.project(t), made.forge, effects: GitDeploy, options: options)

  # the commit written, and accepted by the project's forge when it has one
  defp made(actor, input, t) do
    name = "refs/heads/" <> input.branch

    write = [
      message: input.message,
      create: input.create == true,
      options: options(input)
    ]

    case GitSource.write(
           actor,
           Schemas.project(t),
           input.branch,
           write,
           &build(actor, input, t, &1)
         ) do
      {:ok, nil} -> local(actor, input, t, Store.ref(GitDeploy.repo(t.project_id), name))
      {:ok, f} -> {:ok, %{name: name, sha: f.sha, forge: f}}
      {:error, _} = e -> e
    end
  end

  defp local(_actor, %{on_conflict: "branch"}, _t, _head),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "on_conflict branch opens a pull request, which needs a primary repository on a forge (git_source.get): " <>
           "commit to another branch instead",
         %{reason: "no_forge"}
       )}

  defp local(actor, input, t, head) do
    with {:ok, sha} <- make(actor, input, t, head && head.sha),
         do:
           {:ok,
            %{name: "refs/heads/" <> input.branch, head: head && head.sha, sha: sha, forge: nil}}
  end

  # the commit on the forge's head; one on an older `parent` is kept apart when the caller asked for a branch
  defp build(actor, input, t, head) do
    with {:error, %Error{details: %{reason: "stale_base"}}} when input.on_conflict == "branch" <-
           make(actor, input, t, head),
         {:ok, parent} <- Schemas.resolve(actor, t, GitDeploy.repo(t.project_id), input.parent),
         {:ok, sha} <- make(actor, input, t, parent),
         do: {:diverged, sha}
  end

  # the commit of `input` on branch head `head` (nil: no such branch), stored
  defp make(actor, input, t, head) do
    pid = t.project_id
    repo = GitDeploy.repo(pid)

    with :ok <- fresh(head, input),
         {:ok, changes, blobs} <- changes(input.files),
         {:ok, parent} <- parent(actor, t, repo, head, input, Map.keys(changes)),
         {:ok, base_tree} <- base_tree(pid, parent),
         {:ok, changes} <- moves(pid, base_tree, changes),
         {:ok, tree, trees} <- build(pid, base_tree, changes),
         {:ok, tree, trees} <- root(tree, trees),
         {:ok, [sha]} <- write(pid, blobs ++ trees, commit_body(actor, input, tree, parent)),
         do: {:ok, sha}
  end

  # path => {:put, mode, sha} | :delete, plus the blob objects to store
  defp changes(files) when length(files) > @max_files,
    do: {:error, Error.new(:invalid_input, "at most #{@max_files} files")}

  defp changes(files) do
    files
    |> Enum.reduce_while({:ok, %{}, [], 0}, fn f, {:ok, acc, blobs, total} ->
      path = String.trim(f.path, "/")

      case path_change(path, f, total) do
        {:ok, pairs, blob, total} ->
          {:cont, {:ok, Enum.into(pairs, acc), List.wrap(blob) ++ blobs, total}}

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
         {:ok, from} <- from_path(f),
         {:ok, change, blob} <- change(f, from) do
      total = total + if(blob, do: byte_size(elem(blob, 1)), else: 0)

      if total > @max_total,
        do: {:error, Error.new(:invalid_input, "files over 50 MiB in total")},
        else: {:ok, moved_away(from, path) ++ [{path, change}], blob, total}
    end
  end

  defp from_path(f) do
    case Map.get(f, :from_path) do
      nil ->
        {:ok, nil}

      from ->
        from = String.trim(from, "/")
        with :ok <- valid_path(from), do: {:ok, from}
    end
  end

  # a rename removes the old path
  defp moved_away(nil, _path), do: []
  defp moved_away(path, path), do: []
  defp moved_away(from, _path), do: [{from, :delete}]

  defp change(%{delete: true}, _from), do: {:ok, :delete, nil}

  defp change(%{content: content} = f, _from) when is_binary(content) do
    with {:ok, body} <- decode(content, Map.get(f, :encoding)) do
      if byte_size(body) > @max_file,
        do: {:error, Error.new(:invalid_input, "#{f.path}: over 5 MiB")},
        else: {:ok, {:put, Map.get(f, :mode) || "100644", Object.sha(:blob, body)}, {:blob, body}}
    end
  end

  defp change(_f, from) when is_binary(from), do: {:ok, {:move, from}, nil}

  defp change(f, nil),
    do: {:error, Error.new(:invalid_input, "#{f.path}: content, delete or from_path is required")}

  # a move without new content takes the entry (file or directory) at its old path in the parent's tree
  defp moves(pid, base_tree, changes) do
    Enum.reduce_while(changes, {:ok, changes}, fn
      {path, {:move, from}}, {:ok, acc} ->
        case base_tree && Schemas.at_path(pid, base_tree, from) do
          {:ok, mode, sha} -> {:cont, {:ok, Map.put(acc, path, {:put, mode, sha})}}
          _ -> {:halt, {:error, Error.new(:not_found, "#{from}: no such file or directory")}}
        end

      _, ok ->
        {:cont, ok}
    end)
  end

  defp fresh(head, %{create: true}) when head != nil,
    do: {:error, Error.new(:conflict, "the branch already exists", %{head: Object.hex(head)})}

  defp fresh(_head, _input), do: :ok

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

  defp parent(_actor, t, _repo, head, %{parent: hex} = input, paths) when is_binary(hex) do
    case Object.from_hex(hex) do
      {:ok, ^head} ->
        {:ok, head}

      {:ok, sha} when head != nil ->
        moved(t.project_id, sha, head, paths, input)

      {:ok, _} ->
        {:error, Error.new(:conflict, "the branch no longer exists", %{head: nil})}

      :error ->
        {:error, Error.new(:invalid_input, "parent must be a 40-hex commit id")}
    end
  end

  defp parent(_actor, _t, _repo, nil, %{from: nil}, _paths), do: {:ok, nil}
  defp parent(actor, t, repo, nil, %{from: rev}, _paths), do: Schemas.resolve(actor, t, repo, rev)
  defp parent(_actor, _t, _repo, head, _input, _paths), do: {:ok, head}

  # the branch moved from `base` to `head`: changed paths that differ between the two block a rebase
  defp moved(pid, base, head, paths, input) do
    rebase? = input.rebase == true or input.on_conflict == "rebase"

    conflicts =
      case {Schemas.commit(pid, base), Schemas.commit(pid, head)} do
        {{:ok, b}, {:ok, h}} ->
          Enum.filter(paths, &(entry(pid, b.tree, &1) != entry(pid, h.tree, &1)))

        _ ->
          paths
      end

    details = %{reason: "stale_base", head: Object.hex(head), conflicts: Enum.sort(conflicts)}

    cond do
      rebase? and conflicts == [] ->
        {:ok, head}

      rebase? ->
        {:error, Error.new(:conflict, "the branch moved and changed these files", details)}

      true ->
        {:error, Error.new(:conflict, "the branch moved: fetch its head and retry", details)}
    end
  end

  defp entry(pid, tree, path) do
    case Schemas.at_path(pid, tree, path) do
      {:ok, mode, sha} -> {mode, sha}
      {:error, _} -> nil
    end
  end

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
