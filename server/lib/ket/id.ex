defmodule Ket.ID do
  @moduledoc """
  ID generation and encoding: UUIDv7 with TypeID-style `prefix_` + base32.
  """
  use Boundary, deps: [], exports: []
end
