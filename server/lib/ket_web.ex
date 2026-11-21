defmodule KetWeb do
  @moduledoc """
  Transport: endpoints, routers, controllers, channels, plugs.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Cluster,
      Ket.Computed,
      Ket.Crashes,
      Ket.Error,
      Ket.Flags,
      Ket.Health,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Ops,
      Ket.Revenue,
      Ket.Scripts,
      Ket.Shard,
      Ket.UserKV,
      Ket.Webhooks
    ],
    exports: [Admin, PathDispatch]
end
