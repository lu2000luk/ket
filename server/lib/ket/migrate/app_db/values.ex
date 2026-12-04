defmodule Ket.Migrate.AppDB.Values do
  @moduledoc """
  Value mapping between app DB families for `ket migrate` (11 §10.4). A column has a class: `:sqlite` for every
  SQLite-family column (its values are read with `typeof`, so a BLOB arrives as `{:blob, binary}`), or the Postgres
  class of its type (`:uuid :bytea :json :array :bool :timestamp :timestamptz :date :time :numeric :float :int
  :text`). `convert/3` turns a source value into the target's query param, written the way the target's Ecto adapter
  writes it (ecto_libsql: ISO-8601 text, 0/1 booleans, JSON text, BLOBs; Postgrex: native terms).
  `normalize/1` maps a param or a value read back to one comparable form, for the verify step.
  """
  # the app DB reader is its own boundary: backups use it without the `ket migrate` engine (and its CLI deps)
  use Boundary, top_level?: true, deps: []

  @typedoc "Column class."
  @type class :: atom

  @doc "The class of a Postgres column from its `pg_type.typname` and `typcategory`."
  @spec pg_class(String.t(), String.t()) :: class
  def pg_class("_" <> _, _category), do: :array
  def pg_class(name, _category) when name in ["uuid"], do: :uuid
  def pg_class("bytea", _), do: :bytea
  def pg_class(name, _) when name in ["json", "jsonb"], do: :json
  def pg_class("bool", _), do: :bool
  def pg_class("timestamp", _), do: :timestamp
  def pg_class("timestamptz", _), do: :timestamptz
  def pg_class("date", _), do: :date
  def pg_class(name, _) when name in ["time", "timetz"], do: :time
  def pg_class("numeric", _), do: :numeric
  def pg_class(name, _) when name in ["float4", "float8"], do: :float
  def pg_class(name, _) when name in ["int2", "int4", "int8"], do: :int
  def pg_class(_name, _category), do: :text

  @doc "A source value of class `from` as a param for a target column of class `to`."
  @spec convert(term, class, class) :: term
  def convert(nil, _from, _to), do: nil
  def convert({:blob, bin}, :sqlite, :sqlite), do: blob(bin)
  def convert(value, :sqlite, :sqlite), do: value
  def convert(value, :sqlite, to), do: to_pg(value, to)
  def convert(value, from, :sqlite), do: to_lite(value, from)
  def convert(value, _from, _to), do: value

  defp blob(bin), do: {:blob, :binary.bin_to_list(bin)}

  defp to_lite(v, class) when class in [:uuid, :bytea], do: blob(v)
  defp to_lite(v, class) when class in [:json, :array], do: Jason.encode!(v)
  defp to_lite(v, :bool), do: if(v, do: 1, else: 0)

  # ecto_libsql writes utc_datetime(_usec) as DateTime ISO-8601 ("…Z"); Ket's timestamps are all UTC
  defp to_lite(%NaiveDateTime{} = v, :timestamp), do: NaiveDateTime.to_iso8601(v) <> "Z"
  defp to_lite(%DateTime{} = v, :timestamptz), do: DateTime.to_iso8601(v)
  defp to_lite(%mod{} = v, class) when class in [:date, :time], do: mod.to_iso8601(v)
  defp to_lite(%Decimal{} = v, :numeric), do: Decimal.to_string(v)
  defp to_lite(v, _class), do: v

  defp to_pg(v, :uuid) do
    case unblob(v) do
      <<_::128>> = raw -> raw
      text when byte_size(text) == 36 -> Ecto.UUID.dump!(text)
      other -> other
    end
  end

  defp to_pg(v, class) when class in [:json, :array], do: v |> unblob() |> json()
  defp to_pg(v, :bool) when is_integer(v), do: v != 0
  defp to_pg(v, :timestamp) when is_binary(v), do: NaiveDateTime.from_iso8601!(v)

  defp to_pg(v, :timestamptz) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _offset} -> dt
      {:error, _} -> v |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!("Etc/UTC")
    end
  end

  defp to_pg(v, :date) when is_binary(v), do: Date.from_iso8601!(v)
  defp to_pg(v, :time) when is_binary(v), do: Time.from_iso8601!(v)
  defp to_pg(v, :numeric) when is_float(v), do: Decimal.from_float(v)
  defp to_pg(v, :numeric) when is_integer(v) or is_binary(v), do: Decimal.new(v)
  defp to_pg(v, :float) when is_integer(v), do: v * 1.0
  defp to_pg(v, _class), do: unblob(v)

  # an empty array column is stored as "" by older ecto_libsql versions
  defp json(""), do: []
  defp json(text) when is_binary(text), do: Jason.decode!(text)
  defp json(other), do: other

  defp unblob({:blob, bin}), do: bin
  defp unblob(v), do: v

  @doc "One comparable form of a param or a read value (BLOB tags, timestamps, decimals)."
  @spec normalize(term) :: term
  def normalize({:blob, list}) when is_list(list), do: {:blob, :erlang.list_to_binary(list)}
  def normalize(%NaiveDateTime{} = v), do: {:ts, NaiveDateTime.to_gregorian_seconds(v)}

  def normalize(%DateTime{} = v),
    do:
      {:ts,
       v
       |> DateTime.shift_zone!("Etc/UTC")
       |> DateTime.to_naive()
       |> NaiveDateTime.to_gregorian_seconds()}

  def normalize(%Decimal{} = v), do: {:dec, v |> Decimal.normalize() |> Decimal.to_string()}
  def normalize(v) when is_float(v) and v == trunc(v), do: trunc(v)
  def normalize(v), do: v
end
