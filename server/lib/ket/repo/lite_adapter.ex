defmodule Ket.Repo.Lite.Adapter do
  @moduledoc false
  # `Ecto.Adapters.LibSql` (ecto_libsql 0.9.1) with the two ecto_sql 3.14 gaps filled: `insert_all` calls
  # `Connection.insert/8` (libsql has /7), and repos get `query/1..3` & co from the adapter's
  # `__before_compile__` (libsql's is empty). Everything else is delegated unchanged.
  # It also dumps binaries/uuids as `{:blob, byte_list}` (the NIF decodes that payload as a Vec<u8>): a bare binary
  # that is valid UTF-8 would be stored as TEXT, sorting differently from Postgres (breaks `ORDER BY id`, cursors).
  # shortcut: wraps the libsql adapter, drop it when ecto_libsql supports ecto_sql 3.14 and keeps binaries as
  # blobs; the byte list is slow for large binaries.

  alias Ecto.Adapters.SQL

  @base Ecto.Adapters.LibSql

  for {:behaviour, behaviours} <- @base.__info__(:attributes), behaviour <- behaviours do
    @behaviour behaviour
  end

  for {name, arity} <- @base.__info__(:functions), name not in [:insert_all, :dumpers] do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
  end

  def dumpers(primitive, type) when primitive in [:binary, :binary_id, :uuid],
    do: [type, &blob/1]

  def dumpers(primitive, type), do: @base.dumpers(primitive, type)

  defp blob(bin) when is_binary(bin), do: {:ok, {:blob, :binary.bin_to_list(bin)}}
  defp blob(other), do: {:ok, other}

  defmacro __before_compile__(env), do: SQL.__before_compile__(:ecto_libsql, env)

  def insert_all(meta, schema_meta, header, rows, on_conflict, returning, placeholders, opts) do
    # this module stands in as the connection: insert_all only calls insert/8 on it
    SQL.insert_all(
      meta,
      schema_meta,
      __MODULE__,
      header,
      rows,
      on_conflict,
      returning,
      placeholders,
      opts
    )
  end

  def insert(prefix, table, header, rows, on_conflict, returning, placeholders, _opts),
    do: @base.Connection.insert(prefix, table, header, rows, on_conflict, returning, placeholders)
end
