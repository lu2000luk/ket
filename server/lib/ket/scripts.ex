defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks`, and `Ket.Scripts.Dispatch`: hook
  dispatch over each env's handler registry, sync and `.background` (roadmap #49), and from inside a job for
  always-durable hooks (`Ket.Scripts.Jobs.WebhookReceive`, #59). `Ket.Scripts.DeadLetters`: the discarded jobs of
  the `scripts` queue (03 §10.2). `Ket.Scripts.ElixirHooks`: Elixir hook modules and plugins compiled and loaded into
  the running BEAM without a restart (03 §13, roadmap #60). The control plane arrives with later roadmap steps.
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
      Dispatch.Registry,
      ElixirHooks,
      ElixirHooks.Version,
      HookCatalog,
      Jobs.WebhookReceive,
      Runtime
    ]

  @doc "Oban queues run by `Ket.Jobs` on `jobs` nodes (03 §10.2, 01 §7.5)."
  def jobs, do: [queues: [scripts: 20]]
end
