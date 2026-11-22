defmodule Ket.Ops.GitRemotes.Fields do
  @moduledoc false
  # schema pieces the git_remotes.* inputs and output share (compiled before them)
  alias OpenApiSpex.Schema

  def map_entry,
    do: %Schema{
      type: :object,
      properties: %{
        remote: %Schema{
          type: :string,
          maxLength: 100,
          description: "remote branch or glob (`*` captures), e.g. `main`, `feature/*`"
        },
        local: %Schema{
          type: :string,
          maxLength: 100,
          description: "local branch, `$1`.. insert captures; `env/<env>` deploys to that env"
        }
      },
      required: [:remote, :local],
      additionalProperties: false
    }
end

defmodule Ket.Ops.GitRemotes.Remote do
  @moduledoc false
  # the output of the git_remotes.* Ops (03 §21.6) and its render
  require OpenApiSpex
  alias Ket.Ops.GitRemotes.Fields
  alias Ket.Webhooks
  alias Ket.Webhooks.Incoming
  alias OpenApiSpex.Schema

  @t "2026-11-20T10:00:00.000000Z"

  OpenApiSpex.schema(%{
    title: "GitRemote",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`rmt_` id"},
      project_id: %Schema{type: :string},
      env_id: %Schema{
        type: :string,
        description:
          "environment whose value of auth_secret is the token and that holds the webhook"
      },
      kind: %Schema{type: :string, enum: ["github", "gitlab", "gitea"]},
      url: %Schema{type: :string},
      username: %Schema{type: :string, nullable: true},
      auth_secret: %Schema{type: :string, nullable: true, description: "project secret name"},
      path_prefix: %Schema{type: :string},
      branch_map: %Schema{type: :array, items: Fields.map_entry()},
      auto_deploy: %Schema{type: :string, enum: ["off", "canary", "stable"]},
      canary_percent: %Schema{type: :integer},
      poll_seconds: %Schema{type: :integer},
      enabled: %Schema{type: :boolean},
      webhook: %Schema{
        type: :object,
        nullable: true,
        properties: %{
          id: %Schema{type: :string},
          url: %Schema{type: :string, description: "the payload URL to configure on the host"},
          scheme: %Schema{type: :string},
          secret: %Schema{
            type: :string,
            description:
              "the webhook secret to configure on the host (create only, never to agents)"
          }
        }
      },
      error: %Schema{type: :string, nullable: true, description: "last sync error"},
      failures: %Schema{type: :integer, description: "consecutive failed syncs"},
      paused_reason: %Schema{type: :string, nullable: true},
      last_trigger: %Schema{type: :string, nullable: true},
      branches: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            remote: %Schema{type: :string},
            local: %Schema{type: :string},
            sha: %Schema{
              type: :string,
              nullable: true,
              description: "remote commit last imported"
            },
            commit: %Schema{type: :string, nullable: true, description: "Ket commit it became"},
            error: %Schema{type: :string, nullable: true},
            synced_at: %Schema{type: :string, nullable: true}
          }
        }
      },
      last_sync_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def example,
    do: %{
      id: "rmt_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      env_id: "env_01h455vb4pex5vsknk084sn02q",
      kind: "github",
      url: "https://github.com/acme/app.git",
      username: nil,
      auth_secret: "GITHUB_TOKEN",
      path_prefix: "ket",
      branch_map: [
        %{remote: "main", local: "env/staging"},
        %{remote: "release", local: "env/production"},
        %{remote: "feature/*", local: "$1"}
      ],
      auto_deploy: "stable",
      canary_percent: 10,
      poll_seconds: 300,
      enabled: true,
      webhook: %{
        id: "whk_01h455vb4pex5vsknk084sn02q",
        url: "https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q",
        scheme: "github"
      },
      error: nil,
      failures: 0,
      paused_reason: nil,
      last_trigger: "webhook",
      branches: [
        %{
          remote: "main",
          local: "env/staging",
          sha: "3b18e512dba79e4c8300dd08aeb37f8e728b8dad",
          commit: "ce013625030ba8dba906f756967f9e9ca394464a",
          error: nil,
          synced_at: @t
        }
      ],
      last_sync_at: @t,
      created_by: "mem_01h455vb4pex5vsknk084sn02q",
      created_at: @t,
      updated_at: @t
    }

  def render(r) do
    st = r.state || %{}

    %{
      id: r.id,
      project_id: r.project_id,
      env_id: r.env_id,
      kind: to_string(r.kind),
      url: r.url,
      username: r.username,
      auth_secret: r.auth_secret,
      path_prefix: r.path_prefix || "",
      branch_map: r.branch_map,
      auto_deploy: to_string(r.auto_deploy),
      canary_percent: r.canary_percent,
      poll_seconds: r.poll_seconds,
      enabled: r.enabled,
      webhook:
        r.webhook_id &&
          %{
            id: r.webhook_id,
            url: Webhooks.incoming_url(%Incoming{id: r.webhook_id}),
            scheme: to_string(r.kind)
          },
      error: st["error"],
      failures: st["failures"] || 0,
      paused_reason: st["paused_reason"],
      last_trigger: st["last_trigger"],
      branches:
        for {remote, b} <- Enum.sort(st["branches"] || %{}) do
          %{
            remote: remote,
            local: b["local"],
            sha: b["sha"],
            commit: b["commit"],
            error: b["error"],
            synced_at: b["synced_at"]
          }
        end,
      last_sync_at: r.last_sync_at,
      created_by: r.created_by,
      created_at: r.inserted_at,
      updated_at: r.updated_at
    }
  end
end

defmodule Ket.Ops.GitRemotes.Common do
  @moduledoc false
  # shared fields and steps of git_remotes.create / update: env, secrets, token, webhook
  alias Ket.{Authz, Error, Secrets, Tenancy, Webhooks}
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.{Fields, Remote}
  alias Ket.Scripts.Jobs.SyncRemote
  alias OpenApiSpex.Schema

  def fields,
    do: %{
      env_id: %Schema{
        type: :string,
        description:
          "environment whose value of auth_secret is the token and that holds the webhook (default production)"
      },
      kind: %Schema{
        type: :string,
        enum: ["github", "gitlab", "gitea"],
        description: "host preset: webhook verification and token user (default from the host)"
      },
      username: %Schema{
        type: :string,
        maxLength: 200,
        description:
          "Basic user for the token (default x-access-token on GitHub, oauth2 on GitLab; Gitea: the token owner)"
      },
      auth_secret: %Schema{
        type: :string,
        maxLength: 64,
        description: "name of the project secret holding the token (none: a public repo)"
      },
      token: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 4096,
        description: "stored as auth_secret's value in env_id (needs secrets:write)"
      },
      path_prefix: %Schema{
        type: :string,
        maxLength: 500,
        description: "remote subdirectory that becomes the repo root (holds scripts/)"
      },
      branch_map: %Schema{
        type: :array,
        minItems: 1,
        maxItems: 50,
        items: Fields.map_entry()
      },
      auto_deploy: %Schema{
        type: :string,
        enum: ["off", "canary", "stable"],
        description: "on env branches: deploy, deploy as a canary, or always a deploy request"
      },
      canary_percent: %Schema{type: :integer, minimum: 1, maximum: 100},
      poll_seconds: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 86_400,
        description: "0 = webhook only; else 60..86400 (default 300)"
      },
      webhook: %Schema{
        type: :boolean,
        description: "create the incoming webhook endpoint that triggers syncs (default true)"
      }
    }

  @doc false
  # the link's environment: `env_id` of the project, else production
  def env(t, nil) do
    envs = Tenancy.list_environments(t.project_id)

    case Enum.find(envs, &(&1.kind == :production and &1.slug == "production")) ||
           Enum.find(envs, &(&1.kind == :production)) || List.first(envs) do
      nil -> {:error, Error.new(:invalid_input, "the project has no environment")}
      env -> {:ok, env}
    end
  end

  def env(t, id) do
    case Tenancy.get_environment(id) do
      %{project_id: pid} = env when pid == t.project_id -> {:ok, env}
      _ -> {:error, Error.new(:not_found, "environment not found")}
    end
  end

  @doc false
  # 03 §18: setting the token needs secrets:write on the link's env. Without a token the sync sends the secret's
  # stored value, so naming an existing secret, or pointing a link that has one at another url, env, user or kind,
  # is a reveal: secrets:reveal, human-only (`old` is the link before an update).
  def secrets_allowed(actor, t, env, input, old \\ nil) do
    scope = %{t | env_id: env.id, env: env}
    name = input.auth_secret || (old && old.auth_secret)

    cond do
      input.token != nil ->
        if Authz.can?(actor, "secrets:write", scope),
          do: :ok,
          else: forbidden("setting the token needs secrets:write", "secrets:write")

      not sends_secret?(t, input, old, env, name) ->
        :ok

      actor.kind not in [:agent, :mcp] and Authz.can?(actor, "secrets:reveal", scope) ->
        :ok

      true ->
        forbidden("sending secret #{name} to the remote needs secrets:reveal", "secrets:reveal")
    end
  end

  defp sends_secret?(_t, _input, _old, _env, nil), do: false

  defp sends_secret?(t, input, old, env, name),
    do:
      (renamed?(input, old) or redirected?(input, old, env)) and
        match?({:ok, _}, Secrets.get(t.project_id, name))

  defp renamed?(input, old),
    do: input.auth_secret != nil and input.auth_secret != (old && old.auth_secret)

  defp redirected?(_input, nil, _env), do: false

  defp redirected?(input, old, env) do
    old.env_id != env.id or
      Enum.any?([:url, :username, :kind], fn f ->
        v = Map.get(input, f)
        v != nil and to_string(v) != to_string(Map.get(old, f))
      end)
  end

  defp forbidden(msg, perm), do: {:error, Error.new(:forbidden, msg, %{permission: perm})}

  @doc false
  def put_token(_t, _env, _r, %{token: nil}, _actor), do: :ok

  def put_token(_t, _env, %{auth_secret: nil}, _input, _actor),
    do: {:error, Error.new(:invalid_input, "token needs auth_secret (the secret's name)")}

  def put_token(t, env, r, input, actor) do
    result =
      case Secrets.get(t.project_id, r.auth_secret) do
        {:ok, _} ->
          Secrets.rotate(t.project_id, r.auth_secret, env.id, input.token, actor.id)

        {:error, _} ->
          Secrets.create(
            t,
            %{
              name: r.auth_secret,
              description: "token of the linked git remote #{r.url}",
              values: %{env.id => input.token}
            },
            actor.id
          )
      end

    case result do
      {:error, %Error{}} = e -> e
      {:error, _} -> {:error, Error.new(:invalid_input, "could not store the token")}
      _ -> :ok
    end
  end

  @doc false
  # {:ok, remote, secret | nil}: creates the endpoint when wanted and missing, drops it when unwanted
  def webhook(r, t, env, want) do
    cond do
      want != false and is_nil(r.webhook_id) ->
        attrs = %{
          name: "git-" <> r.id,
          scheme: r.kind,
          description: "triggers syncs of the linked git remote #{r.url}"
        }

        with {:ok, e} <- Webhooks.create_incoming(%{org_id: t.org_id, env_id: env.id}, attrs),
             {:ok, r} <- Remotes.put_webhook(r, e.id),
             do: {:ok, r, e.secret}

      want == false and r.webhook_id != nil ->
        drop_webhook(r, t)

      true ->
        {:ok, r, nil}
    end
  end

  @doc false
  def drop_webhook(%{webhook_id: nil} = r, _t), do: {:ok, r, nil}

  def drop_webhook(r, t) do
    _ = Webhooks.delete_incoming(%{org_id: t.org_id, env_id: r.env_id}, r.webhook_id)
    with {:ok, r} <- Remotes.put_webhook(r, nil), do: {:ok, r, nil}
  end

  @doc false
  # the webhook secret goes to the creating human only (as incoming_webhooks.create)
  def render(actor, r, secret) do
    out = Remote.render(r)

    if secret && actor.kind not in [:agent, :mcp] && out.webhook,
      do: put_in(out.webhook[:secret], secret),
      else: out
  end

  @doc false
  # shortcut: without a running Oban (a test, a node without jobs) the first sync waits for the poll
  def queue_sync(r) do
    SyncRemote.enqueue(r.id, "manual")
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end

defmodule Ket.Ops.GitRemotes.Create do
  @moduledoc "Op `git_remotes.create` (03 §18, §21.6)."
  alias Ket.Error
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.{Common, Remote}
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRemotesCreateInput",
        Map.merge(Common.fields(), %{
          url: %Schema{
            type: :string,
            maxLength: 2048,
            description: "https clone URL, e.g. https://github.com/acme/app.git"
          },
          sync: %Schema{type: :boolean, description: "queue a first sync now (default true)"}
        }),
        [:url, :branch_map]
      )
    )
  end

  use Ket.Op,
    name: "git_remotes.create",
    summary: "Link a git remote",
    description: """
    Pull-mirrors a GitHub, GitLab or Gitea repository into the project's repo. `branch_map` maps remote branches to
    local ones (first match; `feature/*` → `$1`); mapping to `env/<env>` deploys there per `auto_deploy` (stable,
    canary at `canary_percent`, or off = always a deploy request; a protected env always gets a request). Each sync
    fetches the changed branches at depth 1 and commits the subtree at `path_prefix` on the local branch, which then
    refuses direct pushes. Syncs run on the created webhook (configure its url and secret on the host; returned
    only here), every `poll_seconds`, or git_remotes.sync. The link acts as its creator, re-checked on every sync.
    `token` stores the host token in secret `auth_secret` (needs secrets:write); naming an existing secret without
    `token` sends its value to the host, so it needs secrets:reveal.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Remote,
    http: {:post, "/api/v1/projects/:project_id/git/remotes"},
    risk: :egress,
    toolset: :scripts,
    sensitive_inputs: [:token],
    undo: {:inverse, "git_remotes.delete"},
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          url: "https://github.com/acme/app.git",
          auth_secret: "GITHUB_TOKEN",
          path_prefix: "ket",
          branch_map: [
            %{remote: "main", local: "env/staging"},
            %{remote: "release", local: "env/production"},
            %{remote: "feature/*", local: "$1"}
          ],
          auto_deploy: "stable"
        },
        output: %{
          Remote.example()
          | webhook: Map.put(Remote.example().webhook, :secret, "c2VjcmV0LWV4YW1wbGU")
        },
        note: "staging follows main, production follows release, feature branches mirror"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, env} <- Common.env(t, input.env_id),
         :ok <- Common.secrets_allowed(actor, t, env, input),
         {:ok, r} <- create(actor, input, t, env),
         :ok <- Common.put_token(t, env, r, input, actor),
         {:ok, r, secret} <- Common.webhook(r, t, env, input.webhook) do
      if input.sync != false, do: Common.queue_sync(r)

      {:ok, Common.render(actor, r, secret),
       %{
         url: [nil, r.url],
         branch_map: [nil, r.branch_map],
         auto_deploy: [nil, to_string(r.auto_deploy)],
         env_id: [nil, r.env_id],
         auth_secret: [nil, r.auth_secret],
         token: [nil, if(input.token, do: "[redacted]")]
       }}
    end
  end

  defp create(actor, input, t, env) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :token, :webhook, :sync])
      |> Map.put(:env_id, env.id)

    case Remotes.create(t.project_id, GitDeploy.repo(t.project_id), attrs, actor.id) do
      {:ok, r} -> {:ok, r}
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
    end
  end
end

defmodule Ket.Ops.GitRemotes.Update do
  @moduledoc "Op `git_remotes.update` (03 §18, §21.6)."
  alias Ket.Error
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.{Common, Remote}
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRemotesUpdateInput",
        Map.merge(Common.fields(), %{
          id: %Schema{type: :string, description: "`rmt_` id"},
          url: %Schema{type: :string, maxLength: 2048},
          enabled: %Schema{
            type: :boolean,
            description:
              "false pauses the link; true re-arms it, acting as the caller from then on"
          }
        }),
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "git_remotes.update",
    summary: "Update a linked git remote",
    description: """
    Changes a linked remote: url, branch_map, path_prefix, auto_deploy (stable, canary, off), canary_percent,
    poll_seconds, token secret (`auth_secret`, or a new `token` value: needs secrets:write), `webhook` (true creates
    the endpoint, false deletes it) or `enabled`. Without a new `token`, naming an existing secret or changing url,
    env_id, username or kind of a link with a secret needs secrets:reveal; a new kind recreates the webhook. A link pauses itself when its creator loses scripts:write;
    `enabled: true` re-arms it and the link then acts as the caller. Omitted fields keep their value.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Remote,
    http: {:patch, "/api/v1/projects/:project_id/git/remotes/:id"},
    risk: :egress,
    toolset: :scripts,
    sensitive_inputs: [:token],
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          id: "rmt_01h455vb4pex5vsknk084sn02q",
          auto_deploy: "canary",
          canary_percent: 10
        },
        output: %{Remote.example() | auto_deploy: "canary"},
        note: "deploy synced changes as 10 % canaries"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, r} <- Remotes.get(t.project_id, input.id),
         {:ok, env} <- Common.env(t, input.env_id || r.env_id),
         :ok <- Common.secrets_allowed(actor, t, env, input, r),
         {:ok, updated} <- update(actor, r, input, env),
         :ok <- Common.put_token(t, env, updated, input, actor),
         {:ok, updated, secret} <- webhook(updated, r, t, env, input.webhook) do
      {:ok, Common.render(actor, updated, secret), changes(r, updated)}
    end
  end

  defp update(actor, r, input, env) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :id, :token, :webhook])
      |> Map.put(:env_id, env.id)

    by = if input.enabled == true and not r.enabled, do: actor.id

    case Remotes.update(r, attrs, by) do
      {:ok, r} -> {:ok, r}
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
    end
  end

  # a link moved to another env, or to another kind (the verification scheme), takes a new endpoint
  defp webhook(updated, old, t, env, want) do
    if (old.env_id != updated.env_id or old.kind != updated.kind) and updated.webhook_id do
      with {:ok, r, _} <- Common.drop_webhook(%{updated | env_id: old.env_id}, t),
           do: Common.webhook(%{r | env_id: updated.env_id}, t, env, want)
    else
      Common.webhook(updated, t, env, if(is_nil(want), do: updated.webhook_id != nil, else: want))
    end
  end

  defp changes(old, new) do
    for f <-
          ~w(url kind username auth_secret path_prefix branch_map auto_deploy canary_percent poll_seconds enabled env_id webhook_id created_by)a,
        Map.get(old, f) != Map.get(new, f),
        into: %{},
        do: {f, [Map.get(old, f), Map.get(new, f)]}
  end
end

defmodule Ket.Ops.GitRemotes.Delete do
  @moduledoc "Op `git_remotes.delete` (03 §18, §21.6)."
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.{Common, Remote}
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRemotesDeleteInput",
        %{id: %Schema{type: :string, description: "`rmt_` id"}},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "git_remotes.delete",
    summary: "Unlink a git remote",
    description: """
    Removes a linked remote and its webhook endpoint. Its mirrored branches stay and become ordinary branches that
    accept pushes again; nothing deployed changes.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Remote,
    http: {:delete, "/api/v1/projects/:project_id/git/remotes/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "rmt_01h455vb4pex5vsknk084sn02q"},
        output: %{Remote.example() | webhook: nil},
        note: "the removed link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, r} <- Remotes.get(t.project_id, input.id),
         {:ok, r, _} <- Common.drop_webhook(r, t),
         {:ok, _} <- Remotes.delete(r) do
      {:ok, Remote.render(r), %{id: [r.id, nil], url: [r.url, nil]}}
    end
  end
end

defmodule Ket.Ops.GitRemotes.List do
  @moduledoc "Op `git_remotes.list` (03 §18, §21.6)."
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.Remote
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("GitRemotesListInput", Page.input()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRemotesListOutput",
      type: :object,
      properties: %{remotes: %Schema{type: :array, items: Remote}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "git_remotes.list",
    summary: "List linked git remotes",
    description: """
    The project's linked remotes, oldest first: url, branch map, auto_deploy, polling, webhook, and the sync state
    (last error, consecutive failures, pause reason, per remote branch the last imported commit). `limit` per page
    (default 50), pass `next` as `after`.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/remotes"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output: %{remotes: [Remote.example()], next: nil},
        note: "one GitHub link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Remotes.page(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{remotes: Enum.map(rows, &Remote.render/1), next: next}}
  end
end

defmodule Ket.Ops.GitRemotes.Get do
  @moduledoc "Op `git_remotes.get` (03 §18, §21.6)."
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.Remote
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRemotesGetInput",
        %{id: %Schema{type: :string, description: "`rmt_` id"}},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "git_remotes.get",
    summary: "Get a linked git remote",
    description: """
    One linked remote with its sync state: last error and consecutive failures, why it is paused, what triggered the
    last sync, and per remote branch the local branch, the remote commit last imported and the Ket commit it became.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Remote,
    http: {:get, "/api/v1/projects/:project_id/git/remotes/:id"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "rmt_01h455vb4pex5vsknk084sn02q"},
        output: Remote.example(),
        note: "a healthy link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Remotes.get(opts[:target].project_id, input.id), do: {:ok, Remote.render(r)}
  end
end

defmodule Ket.Ops.GitRemotes.Sync do
  @moduledoc """
  Op `git_remotes.sync` (03 §18 `sync_now`, §21.6): syncs a link now. The sync (network, builds) runs in
  `prepare/3`, outside the transaction; `wait: false` queues a `Ket.Scripts.Jobs.SyncRemote` instead.
  """
  alias Ket.Git.Remotes
  alias Ket.Ops.GitRemotes.Common
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.GitRemotes
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "GitRemotesSyncInput",
        %{
          id: %Schema{type: :string, description: "`rmt_` id"},
          wait: %Schema{
            type: :boolean,
            description: "run the sync and answer its result (default true); false queues it"
          }
        },
        [:id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitRemotesSyncOutput",
      type: :object,
      properties: %{
        remote_id: %Schema{type: :string},
        status: %Schema{
          type: :string,
          enum: ["ok", "error", "paused", "queued", "busy"],
          description: "busy: another sync of the link is running"
        },
        error: %Schema{type: :string, nullable: true},
        branches: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              remote: %Schema{type: :string},
              local: %Schema{type: :string},
              remote_sha: %Schema{type: :string, nullable: true},
              commit: %Schema{
                type: :string,
                nullable: true,
                description: "the imported Ket commit"
              },
              status: %Schema{
                type: :string,
                enum: ["ok", "unchanged", "ng", "skipped", "deleted", "forgotten"],
                description:
                  "ok: moved; unchanged: nothing changed under path_prefix; skipped: a template hit a branch the link does not own; deleted/forgotten: gone or unmapped"
              },
              reason: %Schema{type: :string, nullable: true},
              messages: %Schema{type: :array, items: %Schema{type: :string}},
              deploy_request_id: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "git_remotes.sync",
    summary: "Sync a linked git remote now",
    description: """
    Fetches the linked remote's changed branches now (depth 1) and imports them like a webhook-triggered sync:
    per branch ok (moved, deployed or a deploy request written, see messages), unchanged, or ng with the reason
    (build failure, missing path_prefix). A paused link answers `paused`. `wait: false` queues the sync instead.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/git/remotes/:id/sync"},
    risk: :egress,
    toolset: :scripts,
    long_running: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "rmt_01h455vb4pex5vsknk084sn02q"},
        output: %{
          remote_id: "rmt_01h455vb4pex5vsknk084sn02q",
          status: "ok",
          error: nil,
          branches: [
            %{
              remote: "release",
              local: "env/production",
              remote_sha: "3b18e512dba79e4c8300dd08aeb37f8e728b8dad",
              commit: "ce013625030ba8dba906f756967f9e9ca394464a",
              status: "ok",
              reason: nil,
              messages: [
                "production requires approval for deploys",
                "deploy to production waits for approval: /scripts/deploy-requests/dpr_01h455vb4pex5vsknk084sn02q"
              ],
              deploy_request_id: "dpr_01h455vb4pex5vsknk084sn02q"
            }
          ]
        },
        note: "a release that waits for approval"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, r} <- Remotes.get(opts[:target].project_id, input.id),
         {:ok, s} <- if(input.wait == false, do: {:ok, nil}, else: GitRemotes.sync(r, "manual")),
         do: {:ok, Keyword.put(opts, :summary, s)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Remotes.get(opts[:target].project_id, input.id),
         {:ok, s} <- summary(r, input, opts) do
      {:ok, s, %{id: [nil, r.id], status: [nil, s.status]}}
    end
  end

  defp summary(r, input, opts) do
    cond do
      opts[:summary] ->
        {:ok, opts[:summary]}

      input.wait == false ->
        Common.queue_sync(r)
        {:ok, %{remote_id: r.id, status: "queued", error: nil, branches: []}}

      true ->
        GitRemotes.sync(r, "manual")
    end
  end
end
