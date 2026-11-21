defmodule Ket.Flags do
  @moduledoc """
  Feature flags (05). So far the targeting language: `Ket.Flags.Expr` compiles KEX to KIR,
  `Ket.Flags.KIR` loads KIR into the tuple form `Ket.Flags.KIR.Eval` interprets, and `Ket.Flags.Hash` is the
  bucketing hash. Conformance vectors shared with every SDK: `packages/flag-vectors`.
  """
  use Boundary, deps: [], exports: [Expr, KIR, KIR.Eval, Hash]
end
