defmodule KetWeb do
  @moduledoc """
  Transport: endpoints, routers, controllers, channels, plugs.
  """
  use Boundary, deps: [Ket.Health, Ket.Ingest, Ket.Error], exports: [Admin, PathDispatch]
end
