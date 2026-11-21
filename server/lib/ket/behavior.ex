defmodule Ket.Behavior do
  @moduledoc """
  Behavior vectors (02 §9.6, R-16). Today this context holds the numeric kernels (`Ket.Behavior.Kernels`, roadmap
  #148) that spaces, models and jobs (#150), deltas and propensity models (#151) and clusters (#154) build on.
  """
  use Boundary, deps: [Ket.Error, Ket.Native], exports: [Kernels]
end
