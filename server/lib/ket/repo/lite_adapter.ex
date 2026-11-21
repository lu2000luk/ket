defmodule Ket.Repo.Lite.Adapter do
  @moduledoc false
  # `Ecto.Adapters.LibSql` (ecto_libsql 0.9.1) with the two ecto_sql 3.14 gaps filled: `insert_all` calls
  # `Connection.insert/8` (libsql has /7), and repos get `query/1..3` & co from the adapter's
  # `__before_compile__` (libsql's is empty). Everything else is delegated unchanged.
  # shortcut: wraps the libsql adapter, drop it when ecto_libsql supports ecto_sql 3.14.

  alias Ecto.Adapters.SQL

  @base Ecto.Adapters.LibSql

  for {:behaviour, behaviours} <- @base.__info__(:attributes), behaviour <- behaviours do
    @behaviour behaviour
  end

  for {name, arity} <- @base.__info__(:functions), name != :insert_all do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
  end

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
