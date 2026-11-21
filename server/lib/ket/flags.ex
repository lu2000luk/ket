defmodule Ket.Flags do
  @moduledoc """
  Feature flags (05). So far the targeting language: `Ket.Flags.Expr` compiles KEX to KIR,
  `Ket.Flags.KIR` loads KIR into the tuple form `Ket.Flags.KIR.Eval` interprets, and `Ket.Flags.Hash` is the
  bucketing hash. Conformance vectors shared with every SDK: `packages/flag-vectors`. `Ket.Flags.Store` keeps
  definitions, per-environment state and revisions (05 §2.1), validated by `Ket.Flags.Check`.
  """
  use Boundary,
    deps: [Ket.Actor, Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy, Ket.Types.JSON],
    exports: [Check, EnvFlag, Expr, Flag, Hash, KIR, KIR.Eval, Store]
end
