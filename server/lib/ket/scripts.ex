defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks`, and `Ket.Scripts.Dispatch`: hook
  dispatch over each env's handler registry, sync and `.background` (roadmap #49), and from inside a job for
  always-durable hooks (`Ket.Scripts.Jobs.WebhookReceive`, #59), and durable execution (#51): `Ket.Scripts.Jobs.Invoke`, the
  call-site `Ket.Scripts.Dispatch.DurableBuffer` and the edge's hook WAL consumer `Ket.Scripts.Dispatch.WalConsumer`.
  `Ket.Scripts.DeadLetters`: the discarded jobs of the `scripts` and `scripts_spill` queues (03 §10.2).
  `Ket.Scripts.Schedules`: cron schedules (`schedules.cron:<name>`, roadmap #61), fired by the per-minute
  `Ket.Scripts.Jobs.Scheduler` as `Ket.Scripts.Jobs.Cron` jobs. `Ket.Scripts.ElixirHooks`: Elixir hook modules and
  plugins compiled and loaded into the running BEAM without a restart (03 §13, roadmap #60). `Ket.Scripts.Observe`:
  `script_invocations`, `script_logs`, bridge spans, the live tail and ctx capture; `Ket.Scripts.Replay`:
  `scripts.test` and the replay of captured invocations (03 §14, roadmap #57). `Ket.Scripts.EgressPolicy`: a project's
  `net.fetch` egress settings (03 §5.5, roadmap #48).

  Control plane (roadmap #52, 03 §9): `Ket.Scripts.Store` (scripts and versions), `Ket.Scripts.Build` (the build
  pipeline: esbuild, `Ket.Scripts.Deps` for esm.sh imports, the manifest via `Ket.Scripts.Manifest`, artifacts in
  `Ket.Scripts.Bundles`), `Ket.Scripts.Deployments` (deploy, rollback, promote, pause, resume, the registry source)
  and `Ket.Scripts.Capabilities` (validation, escalation, bridge grants). `Ket.Scripts.Canary`: canary verdicts and
  the automatic rollback, steps and promotion run by `Ket.Scripts.Jobs.CanaryMonitor` (03 §9.5, roadmap #58).

  Git (03 §21, roadmap #159): `Ket.Scripts.GitDeploy` (env branches synthesized from the deployments, branch
  builds deduped by tree sha, deploys through pushes, the `Ket.Git.Effects` of the ref-update pipeline) and
  `Ket.Scripts.DeployRequests` (pending deploys of protected environments, approved by a second member).

  External script sources (12 §5, roadmap #233): `Ket.Scripts.External` sends the hooks of a script with runtime
  `external` to n8n, Node-RED, Activepieces, Windmill or any HTTPS workflow.

  Scratchpad (03 §22, roadmap #171): `Ket.Scripts.Scratch` (a source run once as its caller, live events, no
  version) and its per-run process `Ket.Scripts.Scratch.Run`.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Audit,
      Ket.Authz,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Compliance,
      Ket.Computed,
      Ket.ConfigVars,
      Ket.Connectors,
      Ket.Egress,
      Ket.Error,
      Ket.Events,
      Ket.Flags,
      Ket.Git,
      Ket.Hooks,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Otel,
      Ket.Repo,
      Ket.Secrets,
      Ket.Shard,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Types.JSON,
      Ket.UserKV,
      Ket.Webhooks
    ],
    exports: [
      Bridge,
      Bridge.Dispatch,
      Bridge.Grants,
      Build,
      Bundles,
      Canary,
      Capabilities,
      DeadLetters,
      Deployment,
      Deployments,
      DeployRequest,
      DeployRequests,
      Deps,
      DevBridge,
      Dispatch,
      Dispatch.Cache,
      Dispatch.DurableBuffer,
      EgressPolicy,
      Dispatch.Registry,
      Dispatch.WalConsumer,
      ElixirHooks,
      ElixirHooks.Version,
      FlagHook,
      FlagLint,
      EventHooks,
      EventHooks.StoredCounts,
      External,
      GitDeploy,
      GitRemotes,
      HookCatalog,
      HookUser,
      Jobs.CanaryMonitor,
      Jobs.Cron,
      Jobs.Invoke,
      Jobs.PollRemotes,
      Jobs.PruneCaptures,
      Jobs.PruneCtxLinks,
      Jobs.Scheduler,
      Jobs.SyncRemote,
      Jobs.WebhookReceive,
      JourneyNode,
      Manifest,
      Observe,
      Observe.Read,
      Observe.Redact,
      Observe.Settings,
      Observe.Writer,
      Runtime.Cgroup,
      Render,
      Replay,
      Runtime,
      Schedules,
      Schedules.Schedule,
      Scratch,
      Script,
      Store,
      TestCases,
      Version
    ]

  alias Ket.Scripts.{Build, Deployments}
  alias Ket.Scripts.Jobs.{CanaryMonitor, PollRemotes, PruneCaptures, PruneCtxLinks}

  @doc "Per-node children: the build task supervisor and registry, the esm.sh client pool, the quarantine hook."
  def child_specs,
    do:
      Build.child_specs() ++
        [
          # export render slots per node (15 §6.3, KET_RENDER_MAX_CONCURRENCY)
          Registry.child_spec(keys: :duplicate, name: Ket.Scripts.Render.Slots),
          # flags.evaluate:<key> decisions, 60 s (03 §6.2)
          Ket.Scripts.FlagHook,
          # scratch runs (03 §22): started on the node that invokes them, their build-and-invoke tasks
          {DynamicSupervisor, name: Ket.Scripts.Scratch.Sup, strategy: :one_for_one},
          {Task.Supervisor, name: Ket.Scripts.Scratch.Tasks},
          %{
            id: :scripts_quarantine_hook,
            start: {Deployments, :attach, []},
            restart: :temporary
          }
        ]

  @doc """
  Oban queues and crontab run by `Ket.Jobs` on `jobs` nodes (03 §10.2, §14.3, 01 §7.5): `scripts` (durable
  invocations, retries, webhooks, cron) and `scripts_spill` (durable event hooks the edge's hook WAL consumer spilled
  over its budget) and `scripts_cron: 1` (the per-minute schedule tick, away from long `default` jobs); crontab: the per-minute cron scheduler, the daily ctx-capture prune, the hourly ctx-link prune and the per-minute canary
  monitor sweep (03 §9.5) and the per-minute linked-remote poll (03 §21.6).
  """
  def jobs,
    do: [
      queues: [scripts: 20, scripts_spill: 10, scripts_cron: 1],
      crontab: [
        Ket.Scripts.Jobs.Scheduler.cron(),
        PruneCaptures.cron(),
        PruneCtxLinks.cron(),
        CanaryMonitor.cron(),
        PollRemotes.cron()
      ]
    ]
end
