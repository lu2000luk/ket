defmodule Ket.Ops.UiKit.View do
  @moduledoc false
  # shared inputs, schemas, renders and examples of the ui_kit.* Ops (19 §14, roadmap #373)
  alias Ket.Error
  alias Ket.Git.{Object, Store}
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Scripts.GitDeploy
  alias Ket.UiKit
  alias Ket.UiKit.{Manifest, Source}
  alias OpenApiSpex.Schema

  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @uik "uik_01h455vb4pex5vsknk084sn02q"
  @uiv "uiv_01h455vb4pex5vsknk084sn02q"
  @mem "mem_01h455vb4pex5vsknk084sn02q"
  @at "2026-12-01T10:00:00.000000Z"

  def ids, do: %{prj: @prj, env: @env, uik: @uik, uiv: @uiv, mem: @mem}
  def at, do: @at

  def item_ref,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 300,
      description: "`uik_` id or repo path (`ui/survey/calm-nps`, `templates/welcome/email.tsx`)"
    }

  def kind,
    do: %Schema{type: :string, enum: Manifest.kinds(), description: "UI kind"}

  def branch,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 100,
      description: "branch to commit to (created when missing); `env/<env>` deploys"
    }

  def message, do: %Schema{type: :string, minLength: 1, maxLength: 4000}

  defmodule EnvVersion do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiEnvVersion",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        version_id: %Schema{type: :string, description: "`uiv_` id"},
        commit: %Schema{type: :string, description: "the env's deployed commit"},
        status: %Schema{type: :string},
        runtime: %Schema{type: :string, nullable: true},
        deployed_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Version do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiVersion",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`uiv_` id"},
        item_id: %Schema{type: :string},
        tree_sha: %Schema{
          type: :string,
          description: "the item tree (with its imported components and kit)"
        },
        commit: %Schema{type: :string, description: "the first commit seen with this tree"},
        status: %Schema{type: :string, enum: ["ready", "failed"]},
        runtime: %Schema{
          type: :string,
          nullable: true,
          description: "preact@11.2.0 | react@19.3.1"
        },
        output: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "manifest (with defaults), entry, files [{path, sha, bytes}], imports, kit, locales, variants, fixtures, sizes"
        },
        diagnostics: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "{file, line, col, severity, code, message}"
        },
        created_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Binding do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiBinding",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        slot: %Schema{type: :string},
        item_id: %Schema{type: :string},
        item_path: %Schema{type: :string, nullable: true},
        variants: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "{experiment: exp_… | flag: key, map: {variant: variant key | null}}"
        },
        version_id: %Schema{
          type: :string,
          nullable: true,
          description: "the version the env's deployed commit holds; null = the built-in UI shows"
        },
        updated_by: %Schema{type: :string, nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Item do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiItem",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`uik_` id"},
        project_id: %Schema{type: :string},
        kind: %Schema{type: :string},
        path: %Schema{type: :string},
        title: %Schema{type: :string, nullable: true},
        envs: %Schema{type: :array, items: EnvVersion, description: "the version each env runs"},
        bindings: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{env_id: %Schema{type: :string}, slot: %Schema{type: :string}}
          }
        },
        versions: %Schema{
          type: :array,
          items: Version,
          description: "ui_kit.get: the newest 20 versions"
        },
        created_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule CommitResult do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiCommitResult",
      type: :object,
      properties: %{
        item: %Schema{
          allOf: [Item],
          nullable: true,
          description: "the item after the commit (null after a delete)"
        },
        branch: %Schema{type: :string},
        commit: GitSchemas.Commit,
        messages: %Schema{type: :array, items: %Schema{type: :string}},
        deploy_request_id: %Schema{type: :string, nullable: true},
        forge: GitSchemas.Forge
      }
    })
  end

  # --- renders -----------------------------------------------------------------------------------------------

  def render_items(items) do
    ids = Enum.map(items, & &1.id)
    envs = UiKit.env_versions(ids)
    binds = UiKit.item_bindings(ids)

    Enum.map(items, fn i ->
      render_item(i, Map.get(envs, i.id, []), Map.get(binds, i.id, []))
    end)
  end

  def render_item(i, envs, binds),
    do: %{
      id: i.id,
      project_id: i.project_id,
      kind: i.kind,
      path: i.path,
      title: i.title,
      envs: Enum.map(envs, &render_env_version/1),
      bindings: Enum.map(binds, &%{env_id: &1.env_id, slot: &1.slot}),
      created_at: i.inserted_at,
      updated_at: i.updated_at
    }

  def render_env_version({e, v}),
    do: %{
      env_id: e.env_id,
      version_id: v.id,
      commit: e.commit_sha,
      status: v.status,
      runtime: v.runtime,
      deployed_at: e.updated_at
    }

  def render_version(v),
    do: %{
      id: v.id,
      item_id: v.item_id,
      tree_sha: v.tree_sha,
      commit: v.commit_sha,
      status: v.status,
      runtime: v.runtime,
      output: v.output,
      diagnostics: v.diagnostics || [],
      created_at: v.inserted_at
    }

  def render_binding(b, item \\ nil),
    do: %{
      env_id: b.env_id,
      slot: b.slot,
      item_id: b.item_id,
      item_path: item && item.path,
      variants: b.variants,
      version_id:
        case UiKit.env_version(b.env_id, b.item_id) do
          nil -> nil
          v -> v.id
        end,
      updated_by: b.updated_by,
      updated_at: b.updated_at
    }

  # --- examples ----------------------------------------------------------------------------------------------

  def version_example,
    do: %{
      id: @uiv,
      item_id: @uik,
      tree_sha: GitSchemas.sha2(),
      commit: GitSchemas.sha(),
      status: "ready",
      runtime: "preact@11.2.0",
      output: %{
        "entry" => "index.tsx",
        "manifest" => %{"kind" => "survey", "title" => "Calm NPS", "runtime" => "preact"},
        "files" => [%{"path" => "index.tsx", "sha" => GitSchemas.sha2(), "bytes" => 812}],
        "locales" => ["en"],
        "variants" => [],
        "fixtures" => ["first-question"]
      },
      diagnostics: [],
      created_at: @at
    }

  def item_example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: @uik,
          project_id: @prj,
          kind: "survey",
          path: "ui/survey/calm-nps",
          title: "Calm NPS",
          envs: [
            %{
              env_id: @env,
              version_id: @uiv,
              commit: GitSchemas.sha(),
              status: "ready",
              runtime: "preact@11.2.0",
              deployed_at: @at
            }
          ],
          bindings: [%{env_id: @env, slot: "survey"}],
          created_at: @at,
          updated_at: @at
        },
        over
      )

  def binding_example,
    do: %{
      env_id: @env,
      slot: "consent_banner",
      item_id: @uik,
      item_path: "ui/consent_banner/soft",
      variants: nil,
      version_id: @uiv,
      updated_by: @mem,
      updated_at: @at
    }

  def commit_example(item \\ item_example(%{envs: [], bindings: []})),
    do: %{
      item: item,
      branch: "refs/heads/main",
      commit: GitSchemas.commit_example(),
      messages: [],
      deploy_request_id: nil
    }

  # --- repo helpers ------------------------------------------------------------------------------------------

  @doc false
  # the commit of `rev` (default: env_id's deployed commit, else HEAD)
  def commit_of(actor, t, rev, env_id \\ nil)

  def commit_of(_actor, t, nil, env_id) when is_binary(env_id) do
    with {:ok, env} <- env_of(t.project_id, env_id) do
      repo = GitDeploy.repo(t.project_id)

      case Store.ref(repo, GitDeploy.deployed_ref(env.slug)) do
        %{sha: sha} -> {:ok, sha}
        nil -> {:error, Error.new(:not_found, "nothing is deployed to #{env.slug} yet")}
      end
    end
  end

  def commit_of(actor, t, rev, _env_id),
    do: GitSchemas.resolve(actor, t, GitDeploy.repo(t.project_id), rev)

  @doc false
  # the head of `branch`, nil when it does not exist
  def head(pid, branch) do
    case Store.ref(GitDeploy.repo(pid), "refs/heads/" <> branch) do
      %{sha: sha} -> sha
      nil -> nil
    end
  end

  @doc false
  # the scanned item `path` at `commit`
  def item_at(pid, commit, path) do
    {items, _} = Source.scan(pid, commit)

    case items[path] do
      nil -> {:error, Error.new(:not_found, "#{path} is not in #{Object.hex(commit)}")}
      it -> {:ok, it}
    end
  end

  @doc false
  def env_of(pid, env_id) do
    case Ket.Tenancy.get_environment(env_id || "") do
      %{project_id: ^pid, deleted_at: nil} = env -> {:ok, env}
      _ -> {:error, Error.new(:not_found, "environment not found", %{field: "env_id"})}
    end
  rescue
    _ -> {:error, Error.new(:not_found, "environment not found", %{field: "env_id"})}
  end

  @doc false
  # the repo path of a new item
  def path_of("email", name), do: "templates/#{name}/email.tsx"
  def path_of(kind, name), do: "ui/#{kind}/#{name}"

  @doc false
  # file paths of an item relative to its directory, as repo paths (emails are one file)
  def repo_path("templates/" <> _ = path, _rel), do: path
  def repo_path(path, rel), do: path <> "/" <> String.trim(rel, "/")

  @doc false
  # the item view after a commit (nil when the item is gone or the commit is held for approval)
  def item_view(pid, path) do
    case UiKit.get(pid, path) do
      {:ok, i} -> hd(render_items([i]))
      _ -> nil
    end
  end
end
