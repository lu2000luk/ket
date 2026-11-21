defmodule Ket.Keys do
  @moduledoc """
  API keys and tokens: hashing, lookup, revocation.
  """
  use Boundary, deps: [Ket.ID, Ket.Types.JSON], exports: []
end
