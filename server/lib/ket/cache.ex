defmodule Ket.Cache do
  @moduledoc """
  ETS snapshot tables, invalidation over PubSub, Cachex LRUs.
  """
  use Boundary, deps: [], exports: []
end
