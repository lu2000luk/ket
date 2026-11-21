defmodule Ket.Types.JSON do
  @moduledoc """
  JSON object or array column (01 §5.3): `jsonb` on Postgres, `TEXT` on libSQL. Unlike `:map` it also
  takes lists, and unlike `{:array, _}` it never becomes a Postgres array column.
  """
  use Boundary, deps: [], exports: []
  use Ecto.Type

  @impl true
  def type, do: :map

  @impl true
  def cast(value) when is_map(value) or is_list(value), do: {:ok, value}
  def cast(_), do: :error

  @impl true
  def load(value) when is_map(value) or is_list(value), do: {:ok, value}
  def load(_), do: :error

  @impl true
  def dump(value) when is_map(value) or is_list(value), do: {:ok, value}
  def dump(_), do: :error
end
