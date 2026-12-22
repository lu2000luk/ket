defmodule Ket.Ops.GitSource.Schemas do
  @moduledoc false
  # shared views of git_source.* and forge_pull_requests.* (14 §7, §9)
  alias Ket.Git.Object
  alias Ket.GitSource
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias OpenApiSpex.Schema

  @t "2026-11-20T10:00:00.000000Z"
  @pr "fpr_01h455vb4pex5vsknk084sn02q"

  def branch_map,
    do: %Schema{
      type: :array,
      maxItems: 50,
      description:
        "forge branches to local ones, first match wins; empty: `env/<env>` to that environment, the default branch " <>
          "to Ket's default branch, every other branch to the same name",
      items: %Schema{
        type: :object,
        properties: %{
          forge: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 200,
            description: "forge branch or glob (`*` captures)"
          },
          env: %Schema{
            type: :string,
            maxLength: 100,
            description: "environment slug (or `$1`): a push to the branch deploys there"
          },
          local: %Schema{
            type: :string,
            maxLength: 100,
            description: "branch in Ket (or a template with `$1`), when it is no environment"
          },
          auto_deploy: %Schema{
            type: :string,
            enum: ["off", "canary", "stable"],
            description: "with `env`: deploy (default), as a canary, or always a deploy request"
          },
          canary_percent: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 100,
            description: "traffic share of `auto_deploy: canary` (default 10)"
          }
        },
        required: [:forge],
        additionalProperties: false
      }
    }

  def view,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "null when the project never had one",
      properties: %{
        id: %Schema{type: :string, description: "`gsr_` id"},
        project_id: %Schema{type: :string, description: "the project"},
        mode: %Schema{
          type: :string,
          enum: ["ket", "forge"],
          description: "forge: the forge's repository is the primary one; ket: Ket's own is again"
        },
        integration_id: %Schema{
          type: :string,
          description: "the forge integration it connects with"
        },
        kind: %Schema{type: :string, nullable: true, description: "the integration's kind"},
        repository: %Schema{type: :string, description: "the repository's path on the forge"},
        web_url: %Schema{type: :string, nullable: true, description: "its page"},
        clone_url: %Schema{type: :string, description: "its git URL over HTTPS"},
        default_branch: %Schema{type: :string, nullable: true, description: "on the forge"},
        path_prefix: %Schema{
          type: :string,
          description: "folder that holds `scripts/`, empty: the root"
        },
        branch_map: branch_map(),
        write_via: %Schema{
          type: :string,
          enum: ["auto", "push", "api"],
          description:
            "how writes are sent; auto: push, the commit API where commits must be signed"
        },
        protected: %Schema{
          type: :string,
          enum: ["pull_request", "refuse"],
          description: "what a write to a protected branch becomes"
        },
        branch_prefix: %Schema{
          type: :string,
          description: "start of the branches Ket opens pull requests from"
        },
        poll_seconds: %Schema{
          type: :integer,
          description: "how often Ket looks without a webhook; 0: never"
        },
        write_timeout_s: %Schema{
          type: :integer,
          description: "how long one request to the forge may take"
        },
        max_fetch_mib: %Schema{type: :integer, description: "largest download of one sync"},
        fetch_timeout_s: %Schema{
          type: :integer,
          description: "how long the download of one sync may take"
        },
        alert_after: %Schema{type: :integer, description: "failed syncs in a row that alert"},
        write_log_days: %Schema{type: :integer, description: "how long finished writes are kept"},
        status: %Schema{
          type: :string,
          enum: ["new", "ok", "error"],
          description: "of the last sync; new: none yet"
        },
        last_error: %Schema{
          type: :string,
          nullable: true,
          description: "why the last sync failed"
        },
        failures: %Schema{type: :integer, description: "failed syncs in a row"},
        last_trigger: %Schema{
          type: :string,
          nullable: true,
          description: "what started the last sync: webhook, poll, manual, updated"
        },
        last_sync_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "when the last sync ended"
        },
        created_by: %Schema{type: :string, description: "syncs act as this member or key"},
        branches: %Schema{
          type: :array,
          description: "at most 100 followed branches, failed ones first",
          items: %Schema{
            type: :object,
            properties: %{
              forge: %Schema{type: :string, description: "branch on the forge"},
              local: %Schema{type: :string, description: "branch in Ket"},
              sha: %Schema{type: :string, nullable: true, description: "the forge's commit"},
              commit: %Schema{type: :string, nullable: true, description: "Ket's commit for it"},
              error: %Schema{
                type: :string,
                nullable: true,
                description: "why Ket could not follow it, null when it did"
              },
              synced_at: %Schema{
                type: :string,
                format: :"date-time",
                description: "when Ket last looked at this head"
              }
            }
          }
        },
        writes: %Schema{
          type: :array,
          description:
            "the latest 20 writes to the forge that are queued, on their way or failed",
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "`gfw_` id"},
              branch: %Schema{type: :string, description: "branch on the forge"},
              status: %Schema{
                type: :string,
                enum: ["queued", "pending", "failed"],
                description:
                  "queued: waits for the job; pending: sent, no answer yet; failed: given up"
              },
              message: %Schema{type: :string, nullable: true, description: "commit message"},
              error: %Schema{
                type: :string,
                nullable: true,
                description: "why the last try failed"
              },
              created_by: %Schema{type: :string, description: "who made the change"},
              created_at: %Schema{
                type: :string,
                format: :"date-time",
                description: "when the change was made"
              }
            }
          }
        },
        created_at: %Schema{
          type: :string,
          format: :"date-time",
          description: "when it was first set"
        },
        updated_at: %Schema{
          type: :string,
          format: :"date-time",
          description: "last change of settings or state"
        }
      }
    }

  def example,
    do: %{
      id: "gsr_01h455vb4pex5vsknk084sn02q",
      project_id: GitSchemas.ids().prj,
      mode: "forge",
      integration_id: "int_01h455vb4pex5vsknk084sn02q",
      kind: "github",
      repository: "acme/app",
      web_url: "https://github.com/acme/app",
      clone_url: "https://github.com/acme/app.git",
      default_branch: "main",
      path_prefix: "",
      branch_map: [
        %{forge: "production", env: "production"},
        %{forge: "main", local: "main"},
        %{forge: "*", local: "$1"}
      ],
      write_via: "auto",
      protected: "pull_request",
      branch_prefix: "ket/",
      poll_seconds: 60,
      write_timeout_s: 60,
      max_fetch_mib: 200,
      fetch_timeout_s: 600,
      alert_after: 3,
      write_log_days: 90,
      status: "ok",
      last_error: nil,
      failures: 0,
      last_trigger: "webhook",
      last_sync_at: @t,
      created_by: GitSchemas.ids().mem,
      branches: [
        %{
          forge: "production",
          local: "env/production",
          sha: GitSchemas.sha(),
          commit: GitSchemas.sha(),
          error: nil,
          synced_at: @t
        }
      ],
      writes: [],
      created_at: @t,
      updated_at: @t
    }

  def render(nil), do: nil

  def render(s) do
    s
    |> Map.take(
      ~w(id project_id integration_id repository web_url clone_url default_branch path_prefix branch_map
         branch_prefix poll_seconds write_timeout_s max_fetch_mib fetch_timeout_s alert_after write_log_days last_error
         failures last_trigger last_sync_at
         created_by updated_at)a
    )
    |> Map.merge(%{
      mode: to_string(s.mode),
      kind: GitSource.kind(s),
      write_via: to_string(s.write_via),
      protected: to_string(s.protected),
      status: to_string(s.status),
      branches:
        for r <- GitSource.branches(s, 100) do
          %{
            forge: branch(r.name),
            local: branch(r.local),
            sha: r.sha,
            commit: r.commit,
            error: r.error,
            synced_at: r.synced_at
          }
        end,
      writes:
        for w <- GitSource.open_writes(s, 20) do
          %{
            id: w.id,
            branch: branch(w.name),
            status: to_string(w.status),
            message: w.message,
            error: w.error,
            created_by: w.actor_id,
            created_at: w.inserted_at
          }
        end,
      created_at: s.inserted_at
    })
  end

  def branch(ref), do: String.replace_prefix(ref, "refs/heads/", "")

  # -- syncs ----------------------------------------------------------------------------------------------------------

  def ref_result,
    do: %Schema{
      type: :object,
      properties: %{
        forge: %Schema{type: :string, description: "the forge's branch, or `refs/tags/<tag>`"},
        local: %Schema{type: :string, description: "branch or tag in Ket"},
        sha: %Schema{type: :string, nullable: true, description: "the forge's commit"},
        commit: %Schema{type: :string, nullable: true, description: "Ket's commit for it"},
        status: %Schema{
          type: :string,
          enum: ["ok", "ng", "skipped", "waiting", "deleted", "forgotten"],
          description:
            "ok: moved; skipped: Ket has no such environment or cannot store the name; waiting: a write from Ket is on its way; deleted, forgotten: gone from the forge"
        },
        reason: %Schema{
          type: :string,
          nullable: true,
          description: "why it was refused, skipped or waits"
        },
        messages: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "builds and deploys it caused"
        },
        deploy_request_id: %Schema{
          type: :string,
          nullable: true,
          description: "`dpr_` id when the deploy waits for approval"
        }
      }
    }

  def render_ref(m),
    do: %{
      forge: branch(m.name),
      local: branch(m.local),
      sha: m.sha && Object.hex(m.sha),
      commit: m.commit && Object.hex(m.commit),
      status: m.status,
      reason: m.reason,
      messages: Map.get(m, :messages, []),
      deploy_request_id: Map.get(m, :deploy_request_id)
    }

  # -- pull requests --------------------------------------------------------------------------------------------------

  def pull_request_example,
    do: %{
      id: @pr,
      project_id: GitSchemas.ids().prj,
      integration_id: "int_01h455vb4pex5vsknk084sn02q",
      repository: "acme/app",
      number: 42,
      url: "https://github.com/acme/app/pull/42",
      title: "add welcome-mail",
      source_branch: "ket/ada/3b18e512db",
      target_branch: "main",
      head_sha: GitSchemas.sha(),
      state: "open",
      opened_by_ket: true,
      created_by: GitSchemas.ids().mem,
      reason: "main only takes pull requests",
      created_at: @t,
      updated_at: @t
    }

  def render_pull_request(p) do
    p
    |> Map.take(
      ~w(id project_id integration_id repository number url title source_branch target_branch head_sha
         opened_by_ket created_by reason updated_at)a
    )
    |> Map.merge(%{state: to_string(p.state), created_at: p.inserted_at})
  end
end

defmodule Ket.Ops.GitSource.PullRequest do
  @moduledoc false
  # the output of the forge_pull_requests.* Ops
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ForgePullRequest",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`fpr_` id"},
      project_id: %Schema{type: :string, description: "the project"},
      integration_id: %Schema{
        type: :string,
        description: "the forge integration it was opened with"
      },
      repository: %Schema{type: :string, description: "the repository's path on the forge"},
      number: %Schema{type: :integer, description: "as the forge counts (GitLab: iid)"},
      url: %Schema{type: :string, nullable: true, description: "its page on the forge"},
      title: %Schema{
        type: :string,
        nullable: true,
        description: "its title, the commit message's first line"
      },
      source_branch: %Schema{type: :string, description: "the branch that holds the change"},
      target_branch: %Schema{type: :string, description: "the branch it is for"},
      head_sha: %Schema{type: :string, nullable: true, description: "the source branch's commit"},
      state: %Schema{
        type: :string,
        enum: ["open", "merged", "closed"],
        description: "as Ket last saw it"
      },
      opened_by_ket: %Schema{type: :boolean, description: "false: someone opened it on the forge"},
      created_by: %Schema{
        type: :string,
        nullable: true,
        description: "who made the change in Ket"
      },
      reason: %Schema{
        type: :string,
        nullable: true,
        description: "why the write could not go to target_branch itself"
      },
      created_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when Ket opened or first saw it"
      },
      updated_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when Ket last changed it"
      }
    }
  })
end

defmodule Ket.Ops.GitSource.Get do
  @moduledoc "Op `git_source.get` (14 §7.1, §9)."
  alias Ket.GitSource
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("GitSourceGetInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitSourceGetOutput",
      type: :object,
      properties: %{source: GS.view()}
    })
  end

  use Ket.Op,
    name: "git_source.get",
    summary: "Get the project's git source",
    description: """
    Where the project's primary git repository is. Mode forge: on GitHub, GitLab, Bitbucket, Gitea or Forgejo; Ket
    follows it, every write from Ket goes there first, and a push to a branch mapped to an environment deploys. Shows
    the settings, the sync state (last error, failures in a row), what each branch was last followed as, and writes
    that are queued, on their way or failed. `source` null or mode ket: Ket's own repository is the primary.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/git/source"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output: %{source: GS.example()},
        note: "a project on GitHub"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, %{source: GS.render(GitSource.get(opts[:target].project_id))}}
end

defmodule Ket.Ops.GitSource.Update do
  @moduledoc """
  Op `git_source.update` (14 §7.1, §9). `prepare/3` asks the forge (repository, branches, credentials) outside the
  transaction.
  """
  alias Ket.{Authz, Error, GitSource, Tenancy}
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitSourceUpdateInput", %{
        mode: %Schema{
          type: :string,
          enum: ["forge", "ket"],
          description:
            "forge (default on first set): the forge's repository is the primary one; ket: back to Ket's own, which keeps what it has"
        },
        integration: %Schema{
          type: :string,
          maxLength: 200,
          description:
            "the forge install (`int_` id or name; kinds github, gitlab, bitbucket, bitbucket_dc, gitea, forgejo) visible from the project; required on first set"
        },
        repository: %Schema{
          type: :string,
          maxLength: 300,
          description:
            "owner/name (GitLab group/subgroup/project, Data Center PROJECT/slug), see forges.repos; required on first set"
        },
        path_prefix: %Schema{
          type: :string,
          maxLength: 500,
          description: "folder of the repository that holds scripts/ (default: its root)"
        },
        branch_map: GS.branch_map(),
        write_via: %Schema{
          type: :string,
          enum: ["auto", "push", "api"],
          description:
            "how Ket's writes reach the forge: git push, its commit API (commits it signs), or auto: push unless the branch requires signed commits"
        },
        protected: %Schema{
          type: :string,
          enum: ["pull_request", "refuse"],
          description:
            "a write to a protected branch becomes a branch and a pull request (default) or fails with forge_protected"
        },
        branch_prefix: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 40,
          description: "start of the branches Ket opens pull requests from (default `ket/`)"
        },
        poll_seconds: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 86_400,
          description:
            "how often to look at the forge besides its webhooks, checked once a minute (default 60; 0: webhooks only)"
        },
        write_timeout_s: %Schema{
          type: :integer,
          minimum: 5,
          maximum: 300,
          description: "how long a call of a write may take (default 60)"
        },
        max_fetch_mib: %Schema{
          type: :integer,
          minimum: 10,
          maximum: 2_000,
          description: "largest history one sync may download (default 200)"
        },
        fetch_timeout_s: %Schema{
          type: :integer,
          minimum: 30,
          maximum: 3_600,
          description: "how long that download may take (default 600)"
        },
        alert_after: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 1_000,
          description: "failed syncs in a row before `git_source.failing` is sent (default 3)"
        },
        write_log_days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 3_650,
          description: "days to keep the record of finished writes (default 90)"
        }
      })
    )
  end

  use Ket.Op,
    name: "git_source.update",
    summary: "Set the project's git source",
    description: """
    Makes a repository on a forge the project's primary one (mode forge), or changes how Ket works with it. Ket
    checks the repository with the integration's credentials, takes over its branches and tags (they win over Ket's
    own) and follows every push: a branch mapped to an environment by branch_map deploys like a push to Ket. From
    then on pushes to Ket are refused, linked remotes are switched off, and commits, branches and deploys made in Ket
    go to the forge first. Mode ket makes Ket's repository the primary again. Needs scripts:deploy on every
    environment and integrations:read; syncs act as whoever saved this last. Omitted fields keep their value.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Ket.Ops.GitSource.Get.Output,
    http: {:put, "/api/v1/projects/:project_id/git/source"},
    risk: :egress,
    confirm: :always,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          integration: "github",
          repository: "acme/app",
          branch_map: [
            %{forge: "production", env: "production"},
            %{forge: "main", local: "main"},
            %{forge: "*", local: "$1"}
          ]
        },
        output: %{source: GS.example()},
        note: "GitHub is the primary repository, its production branch deploys"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, fields} <- fields(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :fields, fields)}
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, fields} <-
           if(opts[:fields], do: {:ok, opts[:fields]}, else: fields(actor, input, t)),
         {:ok, s, changes} <- GitSource.put(actor, t, fields),
         do: {:ok, %{source: GS.render(s)}, changes}
  end

  defp fields(actor, input, t) do
    with :ok <- allowed(actor, t), do: GitSource.prepare(t, Ket.Op.params(input))
  end

  defp allowed(actor, t) do
    denied =
      Enum.find(
        Tenancy.list_environments(t.project_id),
        &(not Authz.can?(actor, "scripts:deploy", Map.merge(t, %{env_id: &1.id, env: &1})))
      )

    cond do
      denied ->
        forbidden(
          "a git source can deploy to every environment: scripts:deploy is missing on #{denied.slug}",
          "scripts:deploy"
        )

      not Authz.can?(actor, "integrations:read", t) ->
        forbidden("using a forge integration needs integrations:read", "integrations:read")

      true ->
        :ok
    end
  end

  defp forbidden(msg, perm), do: {:error, Error.new(:forbidden, msg, %{permission: perm})}
end

defmodule Ket.Ops.GitSource.Sync do
  @moduledoc """
  Op `git_source.sync` (14 §7.2): follows the forge now. The sync runs in `prepare/3`, outside the transaction;
  `wait: false` queues a `Ket.GitSource.Jobs.Sync` instead.
  """
  alias Ket.GitSource
  alias Ket.GitSource.Follow
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  @max_refs 200

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitSourceSyncInput", %{
        wait: %Schema{
          type: :boolean,
          description: "run the sync and answer its result (default true); false queues it"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GitSourceSyncOutput",
      type: :object,
      properties: %{
        status: %Schema{
          type: :string,
          enum: ["ok", "error", "busy", "queued"],
          description: "busy: another sync or write of the project is running"
        },
        error: %Schema{type: :string, nullable: true, description: "why the sync failed"},
        refs: %Schema{
          type: :array,
          description: "branches and tags that changed, waited or failed, at most 200",
          items: GS.ref_result()
        }
      }
    })
  end

  use Ket.Op,
    name: "git_source.sync",
    summary: "Follow the forge now",
    description: """
    Brings Ket's copy to where the branches and tags of the project's forge repository are, like a push webhook does:
    per ref ok (moved; an environment's branch deployed or wrote a deploy request, see messages), ng with the reason
    (say a failed build), skipped or deleted. `wait: false` queues it. 409 when the primary repository is Ket's own.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/git/source/sync"},
    risk: :egress,
    toolset: :scripts,
    long_running: true,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output: %{
          status: "ok",
          error: nil,
          refs: [
            %{
              forge: "production",
              local: "env/production",
              sha: "3b18e512dba79e4c8300dd08aeb37f8e728b8dad",
              commit: "3b18e512dba79e4c8300dd08aeb37f8e728b8dad",
              status: "ok",
              reason: nil,
              messages: ["deployed scripts/welcome-mail in production"],
              deploy_request_id: nil
            }
          ]
        },
        note: "a push that was missed"
      }
    ]

  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, res} <- sync(input, opts[:target].project_id),
         do: {:ok, Keyword.put(opts, :synced, res)}
  end

  @impl true
  def run(_actor, input, opts) do
    with {:ok, res} <-
           if(opts[:synced],
             do: {:ok, opts[:synced]},
             else: sync(input, opts[:target].project_id)
           ),
         do: {:ok, res, %{status: [nil, res.status]}}
  end

  defp sync(%{wait: false}, project_id) do
    with {:ok, _} <- GitSource.sync_now(project_id),
         do: {:ok, %{status: "queued", error: nil, refs: []}}
  end

  defp sync(_input, project_id) do
    with {:ok, _} <- GitSource.fetch_active(project_id) do
      {:ok, res} = Follow.sync(project_id, "manual")
      refs = for m <- res.refs, m.status != "unchanged", do: GS.render_ref(m)
      {:ok, %{res | refs: Enum.take(refs, @max_refs)}}
    end
  end
end

defmodule Ket.Ops.ForgePullRequests.List do
  @moduledoc "Op `forge_pull_requests.list` (14 §7.5, §9)."
  alias Ket.GitSource
  alias Ket.Ops.GitSource.PullRequest
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ForgePullRequestsListInput",
        Map.merge(Page.input(), %{
          state: %Schema{
            type: :string,
            enum: ["open", "merged", "closed"],
            description: "only those in this state"
          },
          target_branch: %Schema{type: :string, maxLength: 200, description: "the forge's branch"}
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgePullRequestsListOutput",
      type: :object,
      properties: %{
        pull_requests: %Schema{type: :array, items: PullRequest, description: "newest first"},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "forge_pull_requests.list",
    summary: "List the project's forge pull requests",
    description: """
    Pull and merge requests that changes made in Ket became on the project's forge repository, newest first: the
    target branch is protected there, or had moved (on_conflict branch). `reason` says why. Filter by state or
    target_branch. `limit` per page (default 50), pass `next` as `after`.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/forge-pull-requests"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, state: "open"},
        output: %{pull_requests: [GS.pull_request_example()], next: nil},
        note: "what waits for review on the forge"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = [
      state: input.state && String.to_existing_atom(input.state),
      target_branch: input.target_branch
    ]

    with {:ok, {rows, next}} <-
           GitSource.pull_requests(opts[:target].project_id, Page.opts(input) ++ filters),
         do: {:ok, %{pull_requests: Enum.map(rows, &GS.render_pull_request/1), next: next}}
  end
end

defmodule Ket.Ops.ForgePullRequests.Get do
  @moduledoc "Op `forge_pull_requests.get` (14 §7.5, §9)."
  alias Ket.GitSource
  alias Ket.Ops.GitSource.PullRequest
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "ForgePullRequestsGetInput",
        %{id: %Schema{type: :string, description: "`fpr_` id"}},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "forge_pull_requests.get",
    summary: "Get a forge pull request",
    description: """
    One pull or merge request that a change made in Ket became on the project's forge repository: its number and url
    there, both branches, the head commit, who made the change and why it could not go to the target branch itself.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: PullRequest,
    http: {:get, "/api/v1/projects/:project_id/forge-pull-requests/:id"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "fpr_01h455vb4pex5vsknk084sn02q"},
        output: GS.pull_request_example(),
        note: "a save on a protected branch"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- GitSource.pull_request(opts[:target].project_id, input.id),
         do: {:ok, GS.render_pull_request(p)}
  end
end
