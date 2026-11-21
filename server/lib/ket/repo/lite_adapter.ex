defmodule Ket.Repo.Lite.Adapter do
  @moduledoc false
  # `Ecto.Adapters.LibSql` (ecto_libsql 0.9.1) with the two ecto_sql 3.14 gaps filled: `insert_all` calls
  # `Connection.insert/8` (libsql has /7), and repos get `query/1..3` & co from the adapter's
  # `__before_compile__` (libsql's is empty). Everything else is delegated unchanged.
  # It also dumps binaries/uuids as `{:blob, byte_list}` (the NIF decodes that payload as a Vec<u8>): a bare binary
  # that is valid UTF-8 would be stored as TEXT, sorting differently from Postgres (breaks `ORDER BY id`, cursors).
  # The pool runs `Ket.Repo.Lite.Adapter.Conn`, whose BEGIN honors `behavior:` (`Ket.Repo.transact_write/2`).
  # shortcut: wraps the libsql adapter, drop it when ecto_libsql supports ecto_sql 3.14, keeps binaries as
  # blobs and passes begin opts through; the byte list is slow for large binaries.

  alias Ecto.Adapters.SQL

  @base Ecto.Adapters.LibSql

  for {:behaviour, behaviours} <- @base.__info__(:attributes), behaviour <- behaviours do
    @behaviour behaviour
  end

  for {name, arity} <- @base.__info__(:functions), name not in [:insert_all, :dumpers, :init] do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
  end

  # swaps the pool's connection module; the match fails at boot if ecto_libsql changes how it starts the pool
  def init(config) do
    {:ok, %{start: {m, f, [{EctoLibSql, opts}]}} = spec, meta} = @base.init(config)
    {:ok, %{spec | start: {m, f, [{__MODULE__.Conn, opts}]}}, meta}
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

defmodule Ket.Repo.Lite.Adapter.Conn do
  @moduledoc false
  # `EctoLibSql` (the DBConnection module) whose `handle_begin/2` passes `behavior:` (`:deferred` | `:immediate` |
  # `:exclusive`) to the NIF; 0.9.1 drops the opts and always begins DEFERRED.

  @base EctoLibSql
  @behaviour DBConnection

  for {name, arity} <- @base.__info__(:functions), name != :handle_begin do
    args = Macro.generate_arguments(arity, __MODULE__)
    def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
  end

  def handle_begin(opts, state) do
    case EctoLibSql.Native.begin(state, behavior: Keyword.get(opts, :behavior, :deferred)) do
      {:ok, new_state} -> {:ok, :begin, new_state}
      {:error, reason} -> {:error, as_exception(reason), state}
    end
  end

  # DBConnection needs an exception; the NIF returns bare strings
  defp as_exception(reason) when is_exception(reason), do: reason
  defp as_exception(reason), do: %RuntimeError{message: "begin failed: #{inspect(reason)}"}
end
