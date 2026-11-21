defmodule KetWeb do
  @moduledoc """
  Transport: endpoints, routers, controllers, channels, plugs.
  """
  use Boundary, deps: [Ket.Health], exports: [Admin]
end
