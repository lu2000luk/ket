defmodule Ket.Flags do
  @moduledoc """
  Feature flags (05). The targeting language: `Ket.Flags.Expr` compiles KEX to KIR, `Ket.Flags.KIR` loads KIR into
  the tuple form `Ket.Flags.KIR.Eval` interprets, and `Ket.Flags.Hash` is the bucketing hash. `Ket.Flags.Store`
  keeps definitions, per-environment state and revisions (05 §2.1), validated by `Ket.Flags.Check`;
  `Ket.Flags.Payload` builds the §4.3 payload from the stored rows and `Ket.Flags.Eval` evaluates it (§4.4).
  Conformance vectors shared with every SDK: `packages/flag-vectors`.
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
      Ket.UserKV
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
      Payload,
      Snapshot,
      Store,
      StreamHub
    ]
end
