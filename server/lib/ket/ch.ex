defmodule Ket.CH do
  @moduledoc """
  ClickHouse pools (01 §6.2): `Ket.CH.Write`, `Ket.CH.Read`, `Ket.CH.Batch` (`ch`, HTTP RowBinary) and
  `Ket.CH.Repo` (`ecto_ch`, low-volume schema-mapped reads), plus the migrator (`Ket.CH.Migrator`).

  Run one Ket install per ClickHouse server: the `ket_canon` function is server-global, so a second install
  (or database) would overwrite it. Give each its own name through the migrator's `:canon_fn` option.
  """
  use Boundary, deps: [Ket.Config], exports: [Migrator, Repo]

  alias Ket.CH.Migrator

  @pools [
    {Ket.CH.Write, 4, [async_insert: 0, wait_end_of_query: 1]},
    {Ket.CH.Read, 16, [readonly: 2, max_execution_time: 30, max_memory_usage: 2_000_000_000]},
    {Ket.CH.Batch, 4, [max_execution_time: 600, max_memory_usage: 4_000_000_000]}
  ]

  @doc """
  Supervisor child specs for the pools. `opts` are plain connection options:
  `:hostname`, `:port`, `:scheme`, `:username`, `:password`, `:database`.
  """
  @spec child_specs(keyword) :: [Supervisor.child_spec()]
  def child_specs(opts) do
    pools =
      for {name, size, settings} <- @pools do
        Supervisor.child_spec(
          Ch.child_spec([name: name, pool_size: size, settings: settings] ++ opts),
          id: name
        )
      end

    pools ++ [{Ket.CH.Repo, [pool_size: 2] ++ opts}]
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

  @doc "True when the database named in `url` has CH migrations to apply (or does not exist yet)."
  @spec pending?(String.t()) :: boolean
  def pending?(url) do
    opts = conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      Migrator.pending(conn, database: opts[:database]) != []
    rescue
      _ -> true
    after
      GenServer.stop(conn)
    end
  end

  @doc """
  Runs the migrations for the database named in `url`. The database may not exist yet, so the
  migrator connects to `default`.
  """
  @spec migrate(String.t(), String.t() | nil) :: [pos_integer]
  def migrate(url, cluster) do
    opts = conn_opts(url)
    {:ok, conn} = Ch.start_link(Keyword.put(opts, :database, "default"))

    try do
      Migrator.run(conn,
        database: opts[:database],
        cluster: cluster,
        dict_user: opts[:username],
        dict_password: opts[:password]
      )
    after
      GenServer.stop(conn)
    end
  end
end
