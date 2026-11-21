defmodule Ket.ID.Type do
  @moduledoc """
  Ecto type for one id prefix (01 §4.2): `field :org_id, Ket.ID.Type, prefix: "org"`. Casts, dumps and loads
  prefixed strings; the column holds the 16 raw bytes (`uuid` / `BLOB`). A wrong prefix is a cast error.
  """
  use Ecto.ParameterizedType

  @impl true
  def init(opts) do
    prefix = Keyword.fetch!(opts, :prefix)

    prefix in Ket.ID.prefixes() or
      raise ArgumentError, "unregistered id prefix #{inspect(prefix)}"

    %{prefix: prefix}
  end

  @impl true
  def type(_), do: :uuid

  @impl true
  def cast(nil, _), do: {:ok, nil}
  def cast(id, %{prefix: prefix}), do: with({:ok, _} <- Ket.ID.decode(id, prefix), do: {:ok, id})

  @impl true
  def dump(nil, _, _), do: {:ok, nil}
  def dump(id, _, %{prefix: prefix}), do: Ket.ID.decode(id, prefix)

  @impl true
  def load(nil, _, _), do: {:ok, nil}
  def load(<<_::128>> = bin, _, %{prefix: prefix}), do: {:ok, Ket.ID.encode(prefix, bin)}
  def load(_, _, _), do: :error

  @impl true
  def autogenerate(%{prefix: prefix}), do: Ket.ID.generate(prefix)

  @impl true
  def equal?(a, b, _), do: a == b
end
