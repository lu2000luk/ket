defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks`, and `Ket.Scripts.Dispatch`: hook
  dispatch over each env's handler registry, sync and `.background` (roadmap #49), and from inside a job for
  always-durable hooks (`Ket.Scripts.Jobs.WebhookReceive`, #59). `Ket.Scripts.DeadLetters`: the discarded jobs of
  the `scripts` queue (03 §10.2). `Ket.Scripts.Observe`: `script_invocations`, `script_logs`, bridge spans, the
  live tail and ctx capture; `Ket.Scripts.Replay`: `scripts.test` and the replay of captured invocations (03 §14,
  roadmap #57). The control plane arrives with later roadmap steps.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Authz,
      Ket.CH,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Computed,
      Ket.Egress,
      Ket.Error,
      Ket.Events,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Shard,
      Ket.Storage,
      Ket.Tenancy,
      Ket.UserKV
    ],
    exports: [
      Bridge,
      DeadLetters,
      Dispatch,
      Dispatch.Registry,
      HookCatalog,
      Jobs.PruneCaptures,
      Jobs.WebhookReceive,
      Observe,
      Observe.Read,
      Observe.Redact,
      Observe.Settings,
      Observe.Writer,
      Replay,
      Runtime
    ]

  alias Ket.Scripts.Jobs.PruneCaptures

  @doc "Oban queues and crontab run by `Ket.Jobs` on `jobs` nodes (03 §10.2, §14.3, 01 §7.5)."
  def jobs, do: [queues: [scripts: 20], crontab: [PruneCaptures.cron()]]
end
