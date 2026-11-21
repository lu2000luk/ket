defmodule Ket.Flags do
  @moduledoc """
  Feature flags (05). The targeting language: `Ket.Flags.Expr` compiles KEX to KIR, `Ket.Flags.KIR` loads KIR into
  the tuple form `Ket.Flags.KIR.Eval` interprets, and `Ket.Flags.Hash` is the bucketing hash. Flags:
  `Ket.Flags.Payload` builds the §4.3 payload from flag rows and `Ket.Flags.Eval` evaluates it (§4.4).
  Conformance vectors shared with every SDK: `packages/flag-vectors`.
  """
  use Boundary,
    deps: [],
    exports: [Expr, KIR, KIR.Eval, Hash, Payload, Eval, Eval.Result, Eval.Loaded]
end
