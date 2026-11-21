defmodule Ket.Scripts do
  @moduledoc """
  Scripting (03). `Ket.Scripts.Runtime`: the workerd process pool, its invoke client, the watchdog and quarantine
  (roadmap #46). `Ket.Scripts.Bridge`: the bridge workerd calls back into, with the ops catalog (roadmap #47).
  `Ket.Scripts.HookCatalog`: the hook catalog, exported by `mix ket.gen.hooks` (roadmap #49).
  Control plane and dispatch arrive with later roadmap steps.
  """
  use Boundary,
    deps: [Ket.Actor, Ket.Authz, Ket.Computed, Ket.Error, Ket.ID, Ket.Ops, Ket.Shard, Ket.UserKV],
    exports: [Bridge, HookCatalog, Runtime]
end
