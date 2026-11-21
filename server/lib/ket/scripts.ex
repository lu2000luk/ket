defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). For now only `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog
  and quarantine (roadmap #46). Control plane, bridge and dispatch arrive with later roadmap steps.
  """
  use Boundary, deps: [Ket.Error, Ket.ID], exports: [Runtime]
end
