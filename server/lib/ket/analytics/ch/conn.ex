defmodule Ket.CH do
  @moduledoc """
  ClickHouse connection pools (01 §6.2): `Ket.CH.Write`, `Ket.CH.Read`, `Ket.CH.Batch` (`ch`, HTTP RowBinary).

  Internal to the ClickHouse backend (`Ket.Analytics.CH`, 11 §3.1): only `Ket.Analytics` lists this boundary in its
  deps, so a context that names `Ket.CH` fails to compile (`test/ket/boundary_test.exs`). Callers use
  `Ket.Analytics` with the pool atoms `:read`, `:write` and `:batch`.

  The `ket_canon` function is server-global, so a second install (or database) on one ClickHouse server would
  overwrite it: give each its own name with `KET_CH_CANON_FN` (the migrator's `:canon_fn`, `Ket.Query.canon_fn/0`).
  """
  use Boundary, deps: [], exports: []

  @pools [
    {Ket.CH.Write, 4, [async_insert: 0, wait_end_of_query: 1]},
    {Ket.CH.Read, 16, [readonly: 2]},
    {Ket.CH.Batch, 4, [max_execution_time: 600, max_memory_usage: 4_000_000_000]}
  ]

  @doc """
  Supervisor child specs for the pools. `opts` are plain connection options:
  `:hostname`, `:port`, `:scheme`, `:username`, `:password`, `:database`; `read` the limits of one statement of the
  read pool (`KET_QUERY_TIMEOUT_S`, `KET_QUERY_MEMORY_MAX_BYTES`).
  """
  @spec child_specs(keyword, keyword) :: [Supervisor.child_spec()]
  def child_specs(opts, read \\ [max_execution_time: 30, max_memory_usage: 2_000_000_000]) do
    for {name, size, settings} <- @pools do
      settings = if name == Ket.CH.Read, do: settings ++ read, else: settings

      Supervisor.child_spec(
        Ch.child_spec([name: name, pool_size: size, settings: settings] ++ opts),
        id: name
      )
    end
  end

  @doc "The registered pool name of `:read`, `:write` or `:batch`."
  @spec pool(:read | :write | :batch) :: atom
  def pool(:read), do: Ket.CH.Read
  def pool(:write), do: Ket.CH.Write
  def pool(:batch), do: Ket.CH.Batch

  @doc """
  Inserts a pre-encoded RowBinary block (`rows`, in `columns` order) into `table` of the pool's database (01 §6.3).
  Options: `:conn` (default `Ket.CH.Write`), `:settings` (merged over the pool's). Never raises: a pool that is
  not running or a ClickHouse error is `{:error, reason}`.
  """
  @spec insert_rowbinary(String.t(), [String.t()], iodata(), keyword) :: :ok | {:error, term}
  def insert_rowbinary(table, columns, rows, opts \\ []) do
    sql = "INSERT INTO #{table} (#{Enum.join(columns, ", ")}) FORMAT RowBinary"
    conn = Keyword.get(opts, :conn, Ket.CH.Write)

    case Ch.query(conn, sql, rows, encode: false, settings: Keyword.get(opts, :settings, [])) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc "Connection options from a `KET_CH_URL` like `http://user:pass@host:8123/db`."
  @spec conn_opts(String.t()) :: keyword
  def conn_opts(url) do
    uri = URI.parse(url)
    [user, pass] = Enum.take(String.split(uri.userinfo || "", ":", parts: 2) ++ ["", ""], 2)
    db = String.trim_leading(uri.path || "", "/")

    [
      scheme: uri.scheme,
      hostname: uri.host,
      port: uri.port,
      username: URI.decode(user),
      password: URI.decode(pass),
      database: if(db == "", do: "default", else: db)
    ]
  end
end
