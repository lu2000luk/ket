defmodule Ket.Repo do
  @moduledoc """
  App DB facade over `Ket.Repo.PG` (Postgres/AlloyDB) and `Ket.Repo.Lite` (libSQL/Turso), chosen at boot.
  """
  use Boundary, deps: [], exports: []
end
