defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks`, and `Ket.Scripts.Dispatch`: hook
  dispatch over each env's handler registry, sync and `.background` (roadmap #49), and from inside a job for
  always-durable hooks (`Ket.Scripts.Jobs.WebhookReceive`, #59). `Ket.Scripts.DeadLetters`: the discarded jobs of
  the `scripts` queue (03 §10.2).

  Control plane (roadmap #52, 03 §9): `Ket.Scripts.Store` (scripts and versions), `Ket.Scripts.Build` (the build
  pipeline: esbuild, `Ket.Scripts.Deps` for esm.sh imports, the manifest via `Ket.Scripts.Manifest`, artifacts in
  `Ket.Scripts.Bundles`), `Ket.Scripts.Deployments` (deploy, rollback, promote, pause, resume, the registry source)
  and `Ket.Scripts.Capabilities` (validation, escalation, bridge grants).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Audit,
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
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UserKV
    ],
    exports: [
      Bridge,
      Build,
      Bundles,
      Capabilities,
      DeadLetters,
      Deployment,
      Deployments,
      Deps,
      Dispatch,
      Dispatch.Registry,
      HookCatalog,
      Jobs.WebhookReceive,
      Manifest,
      Runtime,
      Script,
      Store,
      Version
    ]

  alias Ket.Scripts.{Build, Deployments}

  @doc "Per-node children: the build task supervisor and registry, the esm.sh client pool, the quarantine hook."
  def child_specs,
    do:
      Build.child_specs() ++
        [
          %{
            id: :scripts_quarantine_hook,
            start: {Deployments, :attach, []},
            restart: :temporary
          }
        ]

  @doc "Oban queues run by `Ket.Jobs` on `jobs` nodes (03 §10.2, 01 §7.5)."
  def jobs, do: [queues: [scripts: 20]]
end
