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
  plugins compiled and loaded into the running BEAM without a restart (03 §13, roadmap #60). The control plane arrives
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
      Ket.Hooks,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Shard,
      Ket.Storage,
      Ket.Types.JSON,
      Ket.UserKV
    ],
    exports: [
      Bridge,
      DeadLetters,
      Dispatch,
      Dispatch.DurableBuffer,
      Dispatch.Registry,
      Dispatch.WalConsumer,
      ElixirHooks,
      ElixirHooks.Version,
      HookCatalog,
      Jobs.Cron,
      Jobs.Invoke,
      Jobs.Scheduler,
      Jobs.WebhookReceive,
      Runtime,
      Schedules,
      Schedules.Schedule
    ]

  @doc """
  Oban queues run by `Ket.Jobs` on `jobs` nodes (03 §10.2, 01 §7.5): `scripts` (durable invocations, retries,
  webhooks, cron) and `scripts_spill` (durable event hooks the edge's hook WAL consumer spilled over its budget).
  """
  def jobs,
    do: [queues: [scripts: 20, scripts_spill: 10], crontab: [Ket.Scripts.Jobs.Scheduler.cron()]]
end
