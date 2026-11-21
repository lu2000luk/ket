defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.Dispatch`: hook dispatch over each env's handler registry, sync and `.background` (roadmap #49,
  catalog `Ket.Scripts.HookCatalog`). The control plane arrives with later roadmap steps.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Authz,
      Ket.Computed,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ops,
      Ket.Shard,
      Ket.UserKV
    ],
    exports: [Bridge, Dispatch, Runtime]
end
