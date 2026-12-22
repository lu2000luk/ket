defmodule Ket.Ops.Git.Schemas do
  @moduledoc false
  # shared inputs, examples and renders of the git_* Ops (03 §18, §21): the REST twins of the git protocol
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.{Object, Store}
  alias Ket.GitSource
  alias Ket.Ops.Scripts.Schemas, as: ScriptSchemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defdelegate project_input(title, extra, required \\ []), to: ScriptSchemas

  @t "2026-11-20T10:00:00.000000Z"
  @sha "3b18e512dba79e4c8300dd08aeb37f8e728b8dad"
  @sha2 "ce013625030ba8dba906f756967f9e9ca394464a"

  def ids, do: ScriptSchemas.ids()
  def sha, do: @sha
  def sha2, do: @sha2
  def time, do: @t

  def rev,
    do: %Schema{
      type: :string,
      maxLength: 1024,
      description: "a commit id, `HEAD`, a branch, a tag or a full ref name (default `HEAD`)"
    }

  def ref_example,
    do: %{name: "refs/heads/main", sha: @sha, updated_by: ids().mem, updated_at: @t}

  def ident_example, do: %{name: "Ada", email: "ada@example.com", time: @t}

  def commit_example,
    do: %{
      sha: @sha,
      tree: @sha2,
      parents: [],
      author: ident_example(),
      committer: ident_example(),
      message: "add welcome-mail\n"
    }

  def repo_example,
    do: %{
      id: "repo_01h455vb4pex5vsknk084sn02q",
      project_id: ids().prj,
      default_branch: "main",
      protected: ["main"],
      max_branches: 100,
      branches: 1,
      clone_path: "/acme/app.git",
      envs: [
        %{
          env_id: ids().env,
          slug: "production",
          branch: "env/production",
          head: @sha,
          deployed: @sha2,
          ahead: 1,
          protected: true,
          pending_request_id: "dpr_01h455vb4pex5vsknk084sn02q"
        }
      ]
    }

  defmodule Forge do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitForgeWrite",
      type: :object,
      nullable: true,
      description:
        "set when the project's primary repository is on a forge: what the forge took before Ket did",
      properties: %{
        repository: %Schema{type: :string, description: "the repository's path on the forge"},
        branch: %Schema{type: :string, description: "the forge's branch"},
        sha: %Schema{type: :string, nullable: true, description: "the forge's commit"},
        url: %Schema{type: :string, nullable: true, description: "the commit's page"},
        pull_request: %Schema{
          type: :object,
          nullable: true,
          description:
            "the pull or merge request the change became because the branch is protected or moved: nothing changed in Ket yet",
          properties: %{
            id: %Schema{type: :string, description: "`fpr_` id"},
            number: %Schema{type: :integer, description: "as the forge counts"},
            url: %Schema{type: :string, nullable: true, description: "its page"},
            source_branch: %Schema{type: :string, description: "the branch that holds the change"},
            target_branch: %Schema{type: :string, description: "the branch it is for"}
          }
        }
      }
    })
  end

  defmodule Ref do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRef",
      type: :object,
      properties: %{
        name: %Schema{type: :string, description: "full ref name, e.g. `refs/heads/main`"},
        sha: %Schema{type: :string, description: "40-hex object id"},
        updated_by: %Schema{type: :string},
        updated_at: %Schema{type: :string, format: :"date-time"},
        forge: Forge
      }
    })
  end

  defmodule Ident do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitIdent",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        email: %Schema{type: :string},
        time: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Commit do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitCommit",
      type: :object,
      properties: %{
        sha: %Schema{type: :string},
        tree: %Schema{type: :string},
        parents: %Schema{type: :array, items: %Schema{type: :string}},
        author: Ident,
        committer: Ident,
        message: %Schema{type: :string}
      }
    })
  end

  defmodule RepoInfo do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRepo",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        default_branch: %Schema{type: :string},
        protected: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "branch globs that refuse non-fast-forward pushes and deletes"
        },
        max_branches: %Schema{type: :integer},
        branches: %Schema{type: :integer, description: "current number of branches"},
        clone_path: %Schema{
          type: :string,
          description: "`/<org>/<project>.git` on the public URL"
        },
        envs: %Schema{
          type: :array,
          description:
            "per environment: its branch, what is deployed, and what waits for approval",
          items: %Schema{
            type: :object,
            properties: %{
              env_id: %Schema{type: :string},
              slug: %Schema{type: :string},
              branch: %Schema{type: :string, description: "`env/<slug>`"},
              head: %Schema{type: :string, nullable: true, description: "the env branch head"},
              deployed: %Schema{
                type: :string,
                nullable: true,
                description: "`refs/ket/deployed/<slug>`: the live set"
              },
              ahead: %Schema{
                type: :integer,
                description: "commits on the branch not deployed (pending or rejected)"
              },
              protected: %Schema{type: :boolean, description: "deploys need a second member"},
              pending_request_id: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  defmodule RefResult do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRefResult",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        old: %Schema{type: :string, nullable: true},
        new: %Schema{type: :string, nullable: true},
        status: %Schema{type: :string, enum: ["ok", "ng"]},
        reason: %Schema{type: :string, nullable: true},
        messages: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "what the update did: deploys, or where a deploy request waits for approval"
        },
        deploy_request_id: %Schema{
          type: :string,
          nullable: true,
          description: "`dpr_` id when the deploy waits for approval"
        },
        forge: Forge
      }
    })
  end

  # -- helpers ------------------------------------------------------------------------------------------------------

  @doc false
  def project(target), do: %{id: target.project_id, org_id: target.org_id}

  @doc false
  def render_ref(r),
    do: %{
      name: r.name,
      sha: Object.hex(r.sha),
      updated_by: r.updated_by,
      updated_at: r.updated_at
    }

  @doc false
  # what the forge took (`Ket.GitSource`), or nil in a project whose primary repository is Ket's
  def render_forge(nil), do: nil

  def render_forge(%GitSource.Forward{source: s, pull_request: pr} = f) do
    %{
      repository: s.repository,
      branch: if(pr, do: pr.source_branch, else: f.branch),
      sha: f.forge_sha,
      url: GitSource.commit_url(s, f.forge_sha, GitSource.kind(s)),
      pull_request: pr && Map.take(pr, [:id, :number, :url, :source_branch, :target_branch])
    }
  end

  @doc false
  # audit changes with the forge's side of the write
  def forge_changes(changes, nil), do: changes

  def forge_changes(changes, f) do
    changes
    |> Map.put(:forge_sha, [nil, f.forge_sha])
    |> Map.merge(if f.pull_request, do: %{pull_request: [nil, f.pull_request.id]}, else: %{})
  end

  @doc false
  # the forge's half of a write: what `prepare/3` sent there, or sent now when the Op runs inside another transaction
  def forwarded(opts, fun),
    do: if(Keyword.has_key?(opts, :forward), do: {:ok, opts[:forward]}, else: fun.())

  @doc false
  def render_repo(repo, target) do
    org = Ket.Tenancy.get_org(target.org_id)
    project = Ket.Tenancy.get_project(target.project_id)

    %{
      id: repo.id,
      project_id: repo.project_id,
      default_branch: repo.default_branch,
      protected: Map.get(repo.settings, "protected", []),
      max_branches: Map.get(repo.settings, "max_branches", 100),
      branches: Store.branch_count(repo),
      clone_path: "/#{org.slug}/#{project.slug}.git",
      envs: GitDeploy.env_status(repo)
    }
  end

  @doc false
  def render_commit(sha, c),
    do: %{
      sha: Object.hex(sha),
      tree: Object.hex(c.tree),
      parents: Enum.map(c.parents, &Object.hex/1),
      author: ident(c.author),
      committer: ident(c.committer),
      message: c.message
    }

  defp ident(value) do
    case Regex.run(~r/\A(.*?) ?<([^>]*)> (-?\d+) ([+-]\d{4})\z/, value) do
      [_, name, email, t, _tz] ->
        %{name: name, email: email, time: DateTime.from_unix!(String.to_integer(t))}

      _ ->
        %{name: value, email: "", time: DateTime.from_unix!(0)}
    end
  end

  @doc false
  # a revision of the project to a commit/object id, or not_found (env refs `actor` cannot see count as unknown)
  def resolve(actor, target, repo, rev) do
    case Git.resolve(actor, project(target), repo, rev || "HEAD") do
      {:ok, sha} -> {:ok, sha}
      :error -> {:error, Error.new(:not_found, "unknown revision #{inspect(rev || "HEAD")}")}
    end
  end

  @doc false
  def commit(project_id, sha) do
    with {:ok, :commit, body} <- Store.body(project_id, sha),
         {:ok, c} <- Object.parse_commit(body) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "#{Object.hex(sha)} is not a commit")}
    end
  end

  @doc false
  # the object at `path` (`""` = the tree itself) under tree `tree`: {:ok, mode, sha}
  def at_path(project_id, tree, path) do
    path
    |> String.split("/", trim: true)
    |> Enum.reduce_while({:ok, "40000", tree}, fn seg, {:ok, mode, sha} ->
      case child(project_id, mode, sha, seg) do
        {m, _, s} -> {:cont, {:ok, m, s}}
        _ -> {:halt, {:error, Error.new(:not_found, "no such path #{inspect(path)}")}}
      end
    end)
  end

  defp child(project_id, "40000", sha, name) do
    with {:ok, :tree, body} <- Store.body(project_id, sha),
         {:ok, entries} <- Object.parse_tree(body),
         do: Enum.find(entries, fn {_, n, _} -> n == name end)
  end

  defp child(_project_id, _mode, _sha, _name), do: nil

  @doc false
  def hex_or_nil(nil), do: {:ok, nil}

  def hex_or_nil(hex) do
    case Object.from_hex(hex) do
      {:ok, sha} -> {:ok, if(sha == Object.zero(), do: nil, else: sha)}
      :error -> {:error, Error.new(:invalid_input, "#{inspect(hex)} is not a 40-hex object id")}
    end
  end

  @doc false
  # an Apply result list with one entry: ok, or the ng reason as an error
  def single({:ok, [%{status: "ok"} = r]}), do: {:ok, r}

  def single({:ok, [%{reason: reason}]}),
    do: {:error, Error.new(:conflict, reason, %{reason: reason})}

  def single({:error, _} = e), do: e
end
