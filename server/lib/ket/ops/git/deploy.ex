defmodule Ket.Ops.Git.DeployRequest do
  @moduledoc false
  # the output of the deploy_requests.* Ops (03 §21.4) and its render
  require OpenApiSpex
  alias Ket.Git.Object
  alias Ket.Scripts.DeployRequests
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "DeployRequest",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dpr_` id"},
      env_id: %Schema{type: :string},
      branch: %Schema{
        type: :string,
        description: "`env/<env>` (or a free branch for branch deployments)"
      },
      commit: %Schema{type: :string, description: "40-hex commit the request deploys"},
      changes: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            op: %Schema{type: :string, enum: ["deploy", "end"]},
            script: %Schema{type: :string},
            slug: %Schema{type: :string},
            version: %Schema{
              type: :string,
              description: "`scv_` deployed (deploy) or ended (end)"
            },
            track: %Schema{type: :string, enum: ["stable", "canary"]},
            rollout_bp: %Schema{type: :integer},
            auto_rollback: %Schema{type: :object},
            base: %Schema{
              type: :string,
              nullable: true,
              description: "the live version when the request was written (conflict check)"
            }
          }
        }
      },
      cap_diff: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
        description:
          "per script slug, the capabilities the deploy adds: approving needs scripts:grant"
      },
      source: %Schema{
        type: :string,
        enum: ["push", "dashboard", "api", "remote", "flag", "forge_pr"],
        description: "forge_pr: a pull request that is not merged yet"
      },
      status: %Schema{
        type: :string,
        enum: ["pending", "applied", "rejected", "superseded", "failed"]
      },
      reason: %Schema{
        type: :string,
        nullable: true,
        description: "why it waits, or the decision's reason"
      },
      message: %Schema{
        type: :string,
        nullable: true,
        description: "the deploy reason (`-o ket.message`)"
      },
      created_by: %Schema{type: :string},
      decided_by: %Schema{type: :string, nullable: true},
      approved_by: %Schema{
        type: :string,
        nullable: true,
        description:
          "forge_pr: the member whose approval counts; it applies once the pull request is merged"
      },
      approved_via: %Schema{
        type: :string,
        nullable: true,
        enum: ["ket", "forge"],
        description: "where they approved"
      },
      approved_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when"
      },
      url: %Schema{type: :string, description: "dashboard link"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @t "2026-11-20T10:00:00.000000Z"

  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "dpr_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          branch: "env/production",
          commit: "3b18e512dba79e4c8300dd08aeb37f8e728b8dad",
          changes: [
            %{
              op: "deploy",
              script: "scr_01h455vb4pex5vsknk084sn02q",
              slug: "welcome-mail",
              version: "scv_01h455vb4pex5vsknk084sn02q",
              track: "stable",
              rollout_bp: 10_000,
              auto_rollback: %{},
              base: "scv_01h455vb4pex5vsknk084sn02r"
            }
          ],
          cap_diff: %{"welcome-mail" => ["kv: write"]},
          source: "push",
          status: "pending",
          reason: "production requires approval for deploys",
          message: nil,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          decided_by: nil,
          approved_by: nil,
          approved_via: nil,
          approved_at: nil,
          url:
            "https://ket.example.com/acme/app/production/deploy-requests/dpr_01h455vb4pex5vsknk084sn02q",
          created_at: @t,
          updated_at: @t
        },
        over
      )

  def render(d),
    do: %{
      id: d.id,
      env_id: d.env_id,
      branch: d.branch,
      commit: Object.hex(d.commit_sha),
      changes: d.changes,
      cap_diff: d.cap_diff,
      source: d.source,
      status: d.status,
      reason: d.reason,
      message: d.message,
      created_by: d.created_by,
      decided_by: d.decided_by,
      approved_by: d.approved_by,
      approved_via: d.approved_via,
      approved_at: d.approved_at,
      url: DeployRequests.url(d),
      created_at: d.inserted_at,
      updated_at: d.updated_at
    }
end

defmodule Ket.Ops.DeployRequests.List do
  @moduledoc "Op `deploy_requests.list` (03 §18, §21.4)."
  alias Ket.Authz
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.DeployRequests
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "DeployRequestsListInput",
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "only this environment"},
          status: %Schema{
            type: :string,
            enum: ["pending", "applied", "rejected", "superseded", "failed"]
          },
          branch: %Schema{type: :string, maxLength: 100, description: "e.g. `env/production`"}
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DeployRequestsListOutput",
      type: :object,
      properties: %{
        deploy_requests: %Schema{type: :array, items: DeployRequest},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "deploy_requests.list",
    summary: "List deploy requests",
    description: """
    Deploys waiting for (or decided by) an environment's approval gate, newest first: pushes to `env/<env>`,
    dashboard deploys to protected envs, deploys whose capabilities need scripts:grant the author lacks, and open pull
    requests on the forge into an environment's branch (source forge_pr, branch `pull/<number>`). Filter by
    env, status (pending, applied, rejected, superseded, failed) or branch; only envs the caller can read. `limit`
    per page (default 50), pass `next` as `after`.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/deploy-requests"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, status: "pending"},
        output: %{deploy_requests: [DeployRequest.example()], next: nil},
        note: "what waits for approval"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    envs =
      for e <- Ket.Tenancy.list_environments(t.project_id),
          input.env_id in [nil, e.id],
          Authz.can?(actor, "scripts:read", %{t | env_id: e.id}),
          do: e.id

    with {:ok, {rows, next}} <-
           DeployRequests.list(
             envs,
             Page.opts(input) ++
               [
                 status: input.status && String.to_existing_atom(input.status),
                 branch: input.branch
               ]
           ),
         do: {:ok, %{deploy_requests: Enum.map(rows, &DeployRequest.render/1), next: next}}
  end
end

defmodule Ket.Ops.DeployRequests.Get do
  @moduledoc "Op `deploy_requests.get` (03 §18, §21.4)."
  alias Ket.{Authz, Error}
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.DeployRequests
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input(
        "DeployRequestsGetInput",
        %{id: %Schema{type: :string, description: "`dpr_` id"}},
        [:id]
      )
    )
  end

  use Ket.Op,
    name: "deploy_requests.get",
    summary: "Get a deploy request",
    description: """
    One deploy request: its env and branch, the commit, the changes (deploy or end per script and track, with the
    live version they were computed against), the capability diff an approver must grant, status and decision.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: DeployRequest,
    http: {:get, "/api/v1/projects/:project_id/deploy-requests/:id"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj, id: "dpr_01h455vb4pex5vsknk084sn02q"},
        output: DeployRequest.example(),
        note: "a pending push to production"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, d} <- DeployRequests.get(t.project_id, input.id) do
      if Authz.can?(actor, "scripts:read", %{t | env_id: d.env_id}),
        do: {:ok, DeployRequest.render(d)},
        else: {:error, Error.new(:not_found, "deploy request not found")}
    end
  end
end

defmodule Ket.Ops.DeployRequests.Decide do
  @moduledoc false
  # the shared input of deploy_requests.approve / reject
  alias Ket.GitSource
  alias Ket.GitSource.PullRequests
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.DeployRequests
  alias OpenApiSpex.Schema

  def input(title),
    do:
      Schemas.env_input(
        title,
        %{
          id: %Schema{type: :string, description: "`dpr_` id"},
          reason: %Schema{type: :string, maxLength: 500, description: "kept on the request"}
        },
        [:id]
      )

  def run(fun, actor, input, opts) do
    t = opts[:target]

    with :ok <- allowed(fun, actor, t, input.id),
         {:ok, d} <- apply(DeployRequests, fun, [actor, t, input.id, input.reason]) do
      # the forge hears of it (14 §7.5)
      GitSource.decided(t.project_id, d)

      {:ok, DeployRequest.render(d),
       %{
         status: ["pending", d.status],
         deploy_request_id: [nil, d.id],
         reason: [nil, d.reason],
         approved_by: [nil, d.approved_by]
       }}
    end
  end

  defp allowed(:reject, _actor, _t, _id), do: :ok

  defp allowed(:approve, actor, t, id) do
    with {:ok, d} <- DeployRequests.get(t.project_id, id),
         do: PullRequests.approvable(actor, t.project_id, d)
  end
end

defmodule Ket.Ops.DeployRequests.Approve do
  @moduledoc "Op `deploy_requests.approve` (03 §18, §21.4): a second member's session only."
  alias Ket.Ops.DeployRequests.Decide
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Scripts.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.DeployRequests.Decide
    OpenApiSpex.schema(Decide.input("DeployRequestsApproveInput"))
  end

  use Ket.Op,
    name: "deploy_requests.approve",
    summary: "Approve a deploy request",
    description: """
    Applies a pending deploy request of this environment: its changes go live in one transaction and
    `refs/ket/deployed/<env>` moves. Needs a second member (not the requester) in a dashboard session, scripts:deploy
    on the env and scripts:grant when the request adds capabilities. A script deployed differently since the
    request was written fails it (status failed, the conflicting scripts in reason); push again to retry. One of source
    forge_pr stays pending with approved_by set: Ket also approves the pull request on the forge, and merging it there
    or with forge_pull_requests.merge deploys. Not possible when the git source's deploy_approval is forge.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: DeployRequest,
    http: {:post, "/api/v1/environments/:env_id/deploy-requests/:id/approve"},
    risk: :write,
    confirm: :always,
    exposure: [:rest],
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, id: "dpr_01h455vb4pex5vsknk084sn02q"},
        output:
          DeployRequest.example(%{
            status: "applied",
            decided_by: "mem_01h455vb4pex5vsknk084sn02r"
          }),
        note: "approve"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:approve, actor, input, opts)
end

defmodule Ket.Ops.DeployRequests.Reject do
  @moduledoc "Op `deploy_requests.reject` (03 §18, §21.4)."
  alias Ket.Ops.DeployRequests.Decide
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Scripts.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.DeployRequests.Decide
    OpenApiSpex.schema(Decide.input("DeployRequestsRejectInput"))
  end

  use Ket.Op,
    name: "deploy_requests.reject",
    summary: "Reject a deploy request",
    description: """
    Rejects a pending deploy request of this environment (the requester may also withdraw their own): nothing live
    changes. The env branch keeps the commit, so it stays ahead of `refs/ket/deployed/<env>` until the next push or
    a revert creates a new request.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: DeployRequest,
    http: {:post, "/api/v1/environments/:env_id/deploy-requests/:id/reject"},
    risk: :write,
    confirm: :always,
    exposure: [:rest],
    toolset: :scripts,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env,
          id: "dpr_01h455vb4pex5vsknk084sn02q",
          reason: "not now"
        },
        output:
          DeployRequest.example(%{
            status: "rejected",
            reason: "not now",
            decided_by: "mem_01h455vb4pex5vsknk084sn02r"
          }),
        note: "reject"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:reject, actor, input, opts)
end

defmodule Ket.Ops.Git.BranchesPromote do
  @moduledoc """
  Op `git_branches.promote` (03 §18, §21.4): moves an env branch to another revision's tree, on the project's forge
  first (14 §7.3).
  """
  alias Ket.Git.{Apply, Object, Store, Walk}
  alias Ket.GitSource
  alias Ket.Ops.Git.Schemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    alias Ket.Ops.Scripts.Schemas, as: ScriptSchemas

    OpenApiSpex.schema(
      ScriptSchemas.env_input(
        "GitBranchesPromoteInput",
        %{
          from: %{
            Schemas.rev()
            | description: "what to promote, e.g. `env/staging` or a commit id"
          },
          canary: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 100,
            description: "deploy as a canary of this percent"
          },
          message: %Schema{type: :string, maxLength: 1000, description: "the deploy reason"}
        },
        [:from]
      )
    )
  end

  use Ket.Op,
    name: "git_branches.promote",
    summary: "Promote a revision to an environment",
    description: """
    Moves `env/<env>` of this environment to the tree of `from` (e.g. `env/staging`): a fast-forward when the env
    branch is an ancestor, otherwise a merge commit with `from`'s tree. Then the usual push pipeline: builds (cached by
    tree), the deploy of the changed scripts (`canary` for a canary), or a pending deploy request when the env needs
    approval or the caller lacks scripts:grant for new capabilities. With a forge as primary repository the branch
    moves there first; a protected one gets a pull request (`forge.pull_request`) and deploys when it is merged.
    """,
    permission: "scripts:deploy",
    resource_key: {:branch, :list},
    scope: :environment,
    input: Input,
    output: Schemas.RefResult,
    http: {:post, "/api/v1/environments/:env_id/git/promote"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, from: "env/staging"},
        output: %{
          name: "refs/heads/env/production",
          old: Schemas.sha2(),
          new: Schemas.sha(),
          status: "ok",
          reason: nil,
          messages: ["deployed scripts/welcome-mail in production"],
          deploy_request_id: nil
        },
        note: "staging to production"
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

  defp forward(actor, input, t, from) do
    opts = [message: message(t, input.from), options: options(input)]
    build = &target(actor, t, &1, from, input.from)
    GitSource.write(actor, Schemas.project(t), "env/" <> t.env.slug, opts, build)
  end

  defp options(input), do: %{message: input.message, canary: input.canary}
  defp message(t, rev), do: "promote #{rev} to env/#{t.env.slug}"

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    pid = t.project_id
    repo = GitDeploy.repo(pid)
    head = Store.ref(repo, GitDeploy.env_ref(t.env.slug))

    with {:ok, from} <- Schemas.resolve(actor, t, repo, input.from),
         {:ok, f} <- Schemas.forwarded(opts, fn -> forward(actor, input, t, from) end),
         {:ok, r} <- move(actor, t, input, head, from, f) do
      changes = %{ref: [Object.hex(head.sha), r.new], from: [nil, input.from]}
      out = r |> Map.put(:forge, Schemas.render_forge(f))
      {:ok, out, Schemas.forge_changes(changes, f)}
    end
  end

  defp move(actor, t, input, head, from, nil) do
    with {:ok, new} <- target(actor, t, head.sha, from, input.from),
         do:
           Schemas.single(
             Apply.ref_update(
               actor,
               Schemas.project(t),
               [%{name: head.name, old: head.sha, new: new}],
               effects: GitDeploy,
               options: options(input)
             )
           )
  end

  # the change waits in a pull request
  defp move(_actor, _t, _input, head, _from, %{pull_request: %{}} = f) do
    hex = Object.hex(head.sha)

    {:ok,
     %{
       name: head.name,
       old: hex,
       new: hex,
       status: "ok",
       reason: nil,
       messages: f.messages,
       deploy_request_id: nil
     }}
  end

  defp move(actor, t, input, _head, _from, f) do
    with {:ok, r} <-
           GitSource.land(actor, Schemas.project(t), f,
             effects: GitDeploy,
             options: options(input)
           ),
         do: {:ok, %{r | messages: f.messages ++ r.messages}}
  end

  defp target(actor, t, head, from, rev) do
    pid = t.project_id

    with {:ok, fc} <- Schemas.commit(pid, from),
         {:ok, hc} <- Schemas.commit(pid, head) do
      cond do
        hc.tree == fc.tree ->
          {:ok, head}

        Walk.ancestor?(&Store.bodies(pid, &1), head, from) ->
          {:ok, from}

        true ->
          {:ok, GitDeploy.write_commit(pid, fc.tree, [head, from], actor.id, message(t, rev))}
      end
    end
  end
end

defmodule Ket.Ops.Environments.ProtectionUpdate do
  @moduledoc "Op `environments.protection_update` (01 §4.5): which changes of an environment need a second member."
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "EnvironmentProtectionUpdateInput",
        %{
          require_approval: %Schema{
            type: :array,
            uniqueItems: true,
            items: %Schema{type: :string, enum: ["scripts:deploy", "flags:write", "ui:deploy"]},
            description:
              "permissions whose changes wait for a second member; [] turns protection off"
          }
        },
        [:require_approval]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvironmentProtection",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        require_approval: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "environments.protection_update",
    summary: "Set an environment's approval gate",
    description: """
    Environment protection: with `scripts:deploy` in `require_approval`, every deploy to this environment (dashboard
    and API deploys, pushes to `env/<env>`, promotions) becomes a pending deploy request that a second member approves
    (deploy_requests.approve) before anything goes live. With `flags:write`, flag state changes (flags.update,
    flags.toggle on, copy_state, restore_revision, upload_targets, rollout plans, scheduled changes) become
    approval requests (approval_requests.approve); the kill switch turning a flag off never waits. With `ui:deploy`,
    UI Kit binds and unbinds wait for approval and env-branch pushes that change UI items become deploy requests.
    """,
    permission: "projects:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/protection"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, require_approval: ["scripts:deploy"]},
        output: %{env_id: Schemas.ids().env, require_approval: ["scripts:deploy"]},
        note: "deploys to production need a second member"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent settings change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = List.wrap(env.settings["require_approval"])
    list = Enum.sort(Enum.uniq(input.require_approval))

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "require_approval", list)
           }) do
      {:ok, %{env_id: env.id, require_approval: list}, %{require_approval: [old, list]}}
    end
  end
end
