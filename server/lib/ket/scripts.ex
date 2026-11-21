defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks`, and `Ket.Scripts.Dispatch`: hook
  dispatch over each env's handler registry, sync and `.background` (roadmap #49), and from inside a job for
  always-durable hooks (`Ket.Scripts.Jobs.WebhookReceive`, #59). `Ket.Scripts.DeadLetters`: the discarded jobs of
  the `scripts` queue (03 §10.2). `Ket.Scripts.Schedules`: cron schedules (`schedules.cron:<name>`, roadmap #61),
  fired by the per-minute `Ket.Scripts.Jobs.Scheduler` as `Ket.Scripts.Jobs.Cron` jobs. The control plane arrives
  with later roadmap steps.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Authz,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Computed,
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Shard,
      Ket.UserKV
    ],
    exports: [
      Bridge,
      DeadLetters,
      Dispatch,
      Dispatch.Registry,
      HookCatalog,
      Jobs.Cron,
      Jobs.Scheduler,
      Jobs.WebhookReceive,
      Runtime,
      Schedules,
      Schedules.Schedule
    ]

  @doc "Oban queues run by `Ket.Jobs` on `jobs` nodes (03 §10.2, 01 §7.5)."
  def jobs, do: [queues: [scripts: 20], crontab: [Ket.Scripts.Jobs.Scheduler.cron()]]
end
