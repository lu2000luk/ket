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
  `net.fetch` egress settings (03 §5.5, roadmap #48). The control plane arrives with later roadmap steps.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Authz,
      Ket.CH,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Computed,
      Ket.ConfigVars,
      Ket.Connectors,
      Ket.Egress,
      Ket.Error,
      Ket.Events,
      Ket.Flags,
      Ket.Hooks,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Secrets,
      Ket.Shard,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UserKV
    ],
    exports: [
      Bridge,
      DeadLetters,
      Dispatch,
      Dispatch.DurableBuffer,
      EgressPolicy,
      Dispatch.Registry,
      Dispatch.WalConsumer,
      ElixirHooks,
      ElixirHooks.Version,
      EventHooks,
      EventHooks.StoredCounts,
      HookCatalog,
      HookUser,
      Jobs.Cron,
      Jobs.Invoke,
      Jobs.PruneCaptures,
      Jobs.Scheduler,
      Jobs.WebhookReceive,
      Observe,
      Observe.Read,
      Observe.Redact,
      Observe.Settings,
      Observe.Writer,
      Replay,
      Runtime,
      Schedules,
      Schedules.Schedule
    ]

  alias Ket.Scripts.Jobs.PruneCaptures

  @doc """
  Oban queues and crontab run by `Ket.Jobs` on `jobs` nodes (03 §10.2, §14.3, 01 §7.5): `scripts` (durable
  invocations, retries, webhooks, cron) and `scripts_spill` (durable event hooks the edge's hook WAL consumer spilled
  over its budget); crontab: the per-minute cron scheduler and the daily ctx-capture prune.
  """
  def jobs,
    do: [
      queues: [scripts: 20, scripts_spill: 10],
      crontab: [Ket.Scripts.Jobs.Scheduler.cron(), PruneCaptures.cron()]
    ]
end
