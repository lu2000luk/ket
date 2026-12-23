defmodule Ket.Ops.Scripts.DeployOps do
  @moduledoc false
  # the shared run of scripts.deploy / rollback / promote / pause / resume: the Deployments call, the result
  # `{deployment, ready}` (or `{deploy_request, ready: false}` in a protected env) and the audit changes. With a forge
  # as primary repository a deploy is committed there first (`forward/3`, 14 §7.3)
  alias Ket.GitSource
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.Scripts.Schemas
  alias Ket.Scripts.{Deployments, FlagLint, GitDeploy, Version}
  alias Ket.Scripts.DeployRequest, as: Request

  def run(fun, actor, input, opts), do: run(fun, actor, input, opts, nil)

  # `f`: what the forge took of it
  def run(_fun, _actor, input, _opts, %GitSource.Forward{pull_request: %{}} = f) do
    {:ok,
     %{
       deployment: nil,
       deploy_request: nil,
       ready: false,
       warnings: f.messages,
       forge: GitSchemas.render_forge(f)
     }, GitSchemas.forge_changes(%{script_id: [nil, input.script_id]}, f)}
  end

  def run(fun, actor, input, opts, f) do
    params = Map.put(params(input), :commit, f && f.sha)

    with {:ok, d} <- apply(Deployments, fun, [actor, opts[:target], params]) do
      :ok = GitSource.settle(f)
      {out, changes} = rendered(d, params)
      out = Map.put(out, :forge, GitSchemas.render_forge(f))
      {:ok, out, GitSchemas.forge_changes(changes, f)}
    end
  end

  defp params(input),
    do: Ket.Op.params(input) |> Map.update(:track, nil, &(&1 && String.to_existing_atom(&1)))

  # the commit of the deploy on the forge's env branch; Ket's checks run first (`Deployments.preview/3`)
  def forward(actor, input, t) do
    with :ok <- GitSource.Migration.unfrozen(t.project_id) do
      if GitSource.active(t.project_id), do: send_commit(actor, input, t), else: {:ok, nil}
    end
  end

  defp send_commit(actor, input, t) do
    with {:ok, p} <- Deployments.preview(actor, t, params(input)) do
      opts = [message: p.message, check: false]

      GitSource.write(actor, GitSchemas.project(t), "env/" <> t.env.slug, opts, fn head ->
        {:ok, GitDeploy.dirs_commit(t.project_id, head, %{p.slug => p.tree}, actor.id, p.message)}
      end)
    end
  end

  defp rendered(%Request{} = r, params) do
    {%{deployment: nil, deploy_request: DeployRequest.render(r), ready: false, warnings: []},
     %{deploy_request_id: [nil, r.id], script_id: [nil, params[:script_id]]}}
  end

  defp rendered(d, _params) do
    {%{
       deployment: Schemas.render_deployment(d),
       deploy_request: nil,
       ready: true,
       warnings: FlagLint.deploy_warnings(d.env_id, Ket.Repo.get!(Version, d.script_version_id))
     },
     %{
       deployment_id: [d.previous_id, d.id],
       script_id: [nil, d.script_id],
       version_id: [nil, d.script_version_id],
       track: [nil, d.track],
       status: [nil, d.status]
     }}
  end
end

defmodule Ket.Ops.Scripts.Deploy do
  @moduledoc "Op `scripts.deploy` (03 §9.3, §18)."
  alias Ket.Ops.Git.DeployRequest
  alias Ket.Ops.Scripts.{DeployOps, DeployResult, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsDeployInput",
        %{
          script_id: Schemas.script_ref(),
          version_id: %Schema{type: :string, description: "`scv_` id of a ready version"},
          track: Schemas.track(),
          rollout_bp: %Schema{
            type: :integer,
            minimum: 0,
            maximum: 10_000,
            description: "canary share in basis points (default 1000 for a canary)"
          },
          auto_rollback: %Schema{
            type: :object,
            description:
              "canary policy: {max_error_rate_x, min_invocations, p99_x, steps: [percent], step_every_s}"
          },
          reason: Schemas.reason()
        },
        [:script_id, :version_id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.deploy",
    summary: "Deploy a script version",
    description: """
    Makes a ready version the live one of its script in the environment: stable (replaces the current stable) or
    canary (a share of users, sticky per user, rollout_bp basis points; needs a stable first). If the version asks
    for capabilities beyond the current grant (for example connectors.main: write), the caller needs scripts:grant
    and agents get confirmation_required listing them. In-flight invocations finish on the old version; new ones
    use the new one. Returns once every node runs it; recorded as a commit on env/<env>. In a protected env it
    returns a pending deploy_request instead (ready: false). With a forge as primary repository the commit goes there
    first; a protected branch gets a pull request (forge.pull_request) and deploys once merged. Undo with
    scripts.rollback.
    """,
    permission: "scripts:deploy",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :environment,
    input: Input,
    output: DeployResult,
    http: {:post, "/api/v1/environments/:env_id/scripts/:script_id/deploy"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    core: true,
    undo: {:inverse, "scripts.rollback"},
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env,
          script_id: "welcome-mail",
          version_id: Schemas.ids().scv
        },
        output: %{deployment: Schemas.deployment_example(), ready: true},
        note: "stable"
      },
      %{
        input: %{
          env_id: Schemas.ids().env,
          script_id: "welcome-mail",
          version_id: Schemas.ids().scv,
          track: "canary",
          rollout_bp: 500
        },
        output: %{
          deployment:
            Schemas.deployment_example(%{track: "canary", rollout_bp: 500, previous_id: nil}),
          ready: true
        },
        note: "5 % canary"
      },
      %{
        input: %{
          env_id: Schemas.ids().env,
          script_id: "welcome-mail",
          version_id: Schemas.ids().scv
        },
        output: %{
          deployment: nil,
          deploy_request: DeployRequest.example(%{source: "dashboard", cap_diff: %{}}),
          ready: false
        },
        note: "a protected environment: the deploy waits for a second member"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, f} <- DeployOps.forward(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :forward, f)}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, f} <-
           Ket.Ops.Git.Schemas.forwarded(opts, fn ->
             DeployOps.forward(actor, input, opts[:target])
           end),
         do: DeployOps.run(:deploy, actor, input, opts, f)
  end
end

defmodule Ket.Ops.Scripts.Rollback do
  @moduledoc "Op `scripts.rollback` (03 §9.5, §18)."
  alias Ket.Ops.Scripts.{DeployOps, DeployResult, Schemas}
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsRollbackInput",
        %{
          script_id: Schemas.script_ref(),
          to_version_id: %Schema{
            type: :string,
            description:
              "`scv_` id to go back to (default: the version the current deployment replaced)"
          },
          track: Schemas.track(),
          reason: Schemas.reason()
        },
        [:script_id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.rollback",
    summary: "Roll a script back",
    description: """
    Stable track: deploys an earlier version again (to_version_id, default the one the current deployment
    replaced) and marks the current deployment rolled_back. No build runs: the version's stored bundle is reused,
    so it is live on every node within about 2 s. Canary track: ends the canary (rolled_back); all users get the
    stable version. A version with more capabilities than the current grant needs scripts:grant. With a forge as
    primary repository the rollback is live at once and its commit follows there.
    """,
    permission: "scripts:deploy",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :environment,
    input: Input,
    output: DeployResult,
    http: {:post, "/api/v1/environments/:env_id/scripts/:script_id/rollback"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail"},
        output: %{
          deployment:
            Schemas.deployment_example(%{version_id: Schemas.ids().scv0, reason: "rollback"}),
          ready: true
        },
        note: "back to the previous version"
      }
    ]

  # only the pick of a version in a protected env is a deploy that waits; any other rollback must not wait for a forge
  @impl true
  def prepare(actor, input, opts) do
    with {:ok, f} <- forward(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :forward, f)}
  end

  defp forward(actor, input, t) do
    if input.to_version_id && input.track != "canary" && GitDeploy.protected?(t.env),
      do: DeployOps.forward(actor, input, t),
      else: {:ok, nil}
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, f} <-
           Ket.Ops.Git.Schemas.forwarded(opts, fn -> forward(actor, input, opts[:target]) end),
         do: DeployOps.run(:rollback, actor, input, opts, f)
  end
end

defmodule Ket.Ops.Scripts.Promote do
  @moduledoc "Op `scripts.promote` (03 §9.5, §18)."
  alias Ket.Ops.Scripts.{DeployOps, DeployResult, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsPromoteInput",
        %{
          script_id: Schemas.script_ref(),
          rollout_bp: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 10_000,
            description:
              "below 10000: only set the canary's share (a manual rollout step); omitted or 10000: promote"
          },
          reason: Schemas.reason()
        },
        [:script_id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.promote",
    summary: "Promote a canary to stable",
    description: """
    Makes the active canary deployment the stable one for every user, in one step: the old stable deployment is
    superseded (and stays the rollback target). Schedules switch to the promoted version. With rollout_bp below
    10000 it only raises (or lowers) the canary's share of users, in basis points, and restarts the automatic step
    clock.
    """,
    permission: "scripts:deploy",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :environment,
    input: Input,
    output: DeployResult,
    http: {:post, "/api/v1/environments/:env_id/scripts/:script_id/promote"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail"},
        output: %{deployment: Schemas.deployment_example(), ready: true},
        note: "promote"
      },
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail", rollout_bp: 2_500},
        output: %{
          deployment:
            Schemas.deployment_example(%{
              track: "canary",
              rollout_bp: 2_500,
              rollout_at: "2026-11-20T10:10:00.000000Z"
            }),
          ready: true
        },
        note: "raise the canary to 25 %"
      }
    ]

  @impl true
  def run(actor, input, opts), do: DeployOps.run(:promote, actor, input, opts)
end

defmodule Ket.Ops.Scripts.Pause do
  @moduledoc "Op `scripts.pause` (03 §9.5, §18)."
  alias Ket.Ops.Scripts.{DeployOps, DeployResult, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsPauseInput",
        %{
          script_id: Schemas.script_ref(),
          track: Schemas.track(),
          reason: Schemas.reason()
        },
        [:script_id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.pause",
    summary: "Pause a script",
    description: """
    Stops the script's live deployment of a track (default stable) in the environment: its hooks no longer run
    (a paused canary leaves everyone on stable; a paused stable leaves only an active canary). Resume with
    scripts.resume.
    """,
    permission: "scripts:deploy",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :environment,
    input: Input,
    output: DeployResult,
    http: {:post, "/api/v1/environments/:env_id/scripts/:script_id/pause"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    undo: {:inverse, "scripts.resume"},
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail", reason: "noisy"},
        output: %{
          deployment: Schemas.deployment_example(%{status: "paused", reason: "noisy"}),
          ready: true
        },
        note: "pause stable"
      }
    ]

  @impl true
  def run(actor, input, opts), do: DeployOps.run(:pause, actor, input, opts)
end

defmodule Ket.Ops.Scripts.Resume do
  @moduledoc "Op `scripts.resume` (03 §9.5, §18)."
  alias Ket.Ops.Scripts.{DeployOps, DeployResult, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptsResumeInput",
        %{
          script_id: Schemas.script_ref(),
          track: Schemas.track(),
          reason: Schemas.reason()
        },
        [:script_id]
      )
    )
  end

  use Ket.Op,
    name: "scripts.resume",
    summary: "Resume a script",
    description: """
    Runs a paused deployment again, or one the watchdog quarantined after repeated kills (the quarantine is lifted
    on every scripts node). Fix the version first when it was quarantined: a still-looping version is quarantined
    again.
    """,
    permission: "scripts:deploy",
    resource_key: {:script, {Ket.Ops.Scripts.Schemas, :slug}},
    scope: :environment,
    input: Input,
    output: DeployResult,
    http: {:post, "/api/v1/environments/:env_id/scripts/:script_id/resume"},
    risk: :write,
    confirm: :production,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail"},
        output: %{deployment: Schemas.deployment_example(), ready: true},
        note: "resume stable"
      }
    ]

  @impl true
  def run(actor, input, opts), do: DeployOps.run(:resume, actor, input, opts)
end

defmodule Ket.Ops.ScriptDeployments.List do
  @moduledoc "Op `script_deployments.list` (added, 03 §9.1): an environment's deployment history."
  alias Ket.Ops.Page
  alias Ket.Ops.Scripts.{Deployment, Schemas}
  alias Ket.Scripts.Deployments
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input(
        "ScriptDeploymentsListInput",
        Map.merge(Page.input(), %{
          script_id: Schemas.script_ref(),
          status: %Schema{
            type: :string,
            enum: ["active", "paused", "superseded", "rolled_back", "quarantined"]
          },
          track: Schemas.track()
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptDeploymentsListOutput",
      type: :object,
      properties: %{deployments: %Schema{type: :array, items: Deployment}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "script_deployments.list",
    summary: "List script deployments",
    description: """
    The environment's script deployments, newest first, live and ended (superseded, rolled_back): who deployed
    which version on which track, the granted capabilities and the rollback chain (previous_id). Filter by script,
    status or track; `limit` per page (default 50), pass `next` as `after`.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/deployments"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, status: "active"},
        output: %{deployments: [Schemas.deployment_example()], next: nil},
        note: "live stable and canary rows"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    script =
      case input.script_id do
        nil -> {:ok, nil}
        ref -> Store.get_script(t.project_id, ref)
      end

    with {:ok, s} <- script,
         {:ok, {ds, next}} <-
           Deployments.list(
             t.env_id,
             Page.opts(input) ++
               [
                 script_id: s && s.id,
                 status: input.status && String.to_existing_atom(input.status),
                 track: input.track && String.to_existing_atom(input.track)
               ]
           ),
         do: {:ok, %{deployments: Enum.map(ds, &Schemas.render_deployment/1), next: next}}
  end
end
