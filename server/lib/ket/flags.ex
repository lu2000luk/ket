defmodule Ket.Flags do
  @moduledoc """
  Feature flags (05). The targeting language: `Ket.Flags.Expr` compiles KEX to KIR, `Ket.Flags.KIR` loads KIR into
  the tuple form `Ket.Flags.KIR.Eval` interprets, and `Ket.Flags.Hash` is the bucketing hash. `Ket.Flags.Store`
  keeps definitions, per-environment state and revisions (05 §2.1), validated by `Ket.Flags.Check`;
  `Ket.Flags.Payload` builds the §4.3 payload from the stored rows and `Ket.Flags.Eval` evaluates it (§4.4).
  `Ket.Flags.Overrides` holds per-user overrides (User Store `$flags.<key>`), `Ket.Flags.Lifecycle` stale
  detection and code references, `Ket.Flags.Schema` the `value_schema` subset of json flags (§9).
  Conformance vectors shared with every SDK: `packages/flag-vectors`.

  Jobs (`jobs/0`, queue `default`): `Ket.Flags.Jobs.Lifecycle` runs the daily lifecycle check, the hourly end of
  archived flags' 30 days and the weekly stale digest (05 §7.2, OD-49).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Error,
      Ket.ID,
      Ket.Keys,
      Ket.Repo,
      Ket.Shard,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UserKV,
      Ket.Webhooks
    ],
    exports: [
      Check,
      EnvFlag,
      Eval,
      Eval.Loaded,
      Eval.Result,
      Expr,
      Flag,
      Hash,
      KIR,
      KIR.Eval,
      Jobs.Lifecycle,
      Lifecycle,
      LifecycleState,
      Overrides,
      Payload,
      Snapshot,
      Store,
      StreamHub
    ]

  @doc "Oban queues and crontab run by `Ket.Jobs` on `jobs` nodes."
  def jobs, do: [queues: [], crontab: Ket.Flags.Jobs.Lifecycle.crons()]
end
