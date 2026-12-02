defmodule Ket.Repo do
  @moduledoc """
  App DB facade over `Ket.Repo.PG` (Postgres/AlloyDB) and `Ket.Repo.Lite` (libSQL/Turso), chosen at boot
  from the URL scheme (01 §5.2):

  | URL | Repo |
  |---|---|
  | `postgres://…`, `postgresql://…` | `Ket.Repo.PG` |
  | `file:/var/lib/ket/app.db` (local file) | `Ket.Repo.Lite` |
  | `libsql://host?authToken=…` (Turso remote) | `Ket.Repo.Lite` |
  | `libsql+replica://host?authToken=…&path=/var/lib/ket/app.db` (embedded replica) | `Ket.Repo.Lite` |

  Either libsql form takes `tls=false` for a libsql-server reached over plain HTTP on a private network.

  Start it with `{Ket.Repo, url: url}` (extra opts go to the repo, e.g. `pool_size`). The usual `Ecto.Repo`
  functions are delegated to the chosen repo; `Repo.stream` is not (01 §5.3, `ecto_libsql` gap).

  Ecto-typed params (schemas, `type/2`) are blob-dumped by the libSQL adapter, but schemaless
  `Repo.insert_all("table", ...)` and raw `Ket.Repo.query/3` params are not: wrap binary values that
  must be BLOBs (ids, hashes, keys) in `blob/1`.
  """
  use Boundary, deps: [Ket.Error], exports: [Dialect, Page]

  alias Ket.Repo.{Lite, PG}

  @delegated [
    all: 1..2,
    one: 1..2,
    one!: 1..2,
    get: 2..3,
    get!: 2..3,
    get_by: 2..3,
    get_by!: 2..3,
    exists?: 1..2,
    aggregate: 2..4,
    preload: 2..3,
    reload: 1..2,
    insert: 1..2,
    insert!: 1..2,
    update: 1..2,
    update!: 1..2,
    delete: 1..2,
    delete!: 1..2,
    insert_or_update: 1..2,
    insert_all: 2..3,
    update_all: 2..3,
    delete_all: 1..2,
    rollback: 1..1,
    in_transaction?: 0..0,
    query: 1..3,
    query!: 1..3
  ]

  for {name, arities} <- @delegated, arity <- arities do
    args = Macro.generate_arguments(arity, __MODULE__)
    @doc false
    def unquote(name)(unquote_splicing(args)), do: impl().unquote(name)(unquote_splicing(args))
  end

  @doc """
  `transact/2` for a transaction that writes. On SQLite it begins IMMEDIATE (takes the write lock up front, waiting
  up to `busy_timeout`), so a read-then-write never fails with SQLITE_BUSY when another connection wrote in between;
  a plain transaction on Postgres.
  """
  def transact_write(fun, opts \\ []) do
    opts = if dialect() == :sqlite, do: Keyword.put(opts, :behavior, :immediate), else: opts
    transact(fun, opts)
  end

  @doc """
  A binary param that stays a BLOB on both adapters, for schemaless inserts and raw queries. ecto_libsql
  stores a bare UTF-8-valid binary as TEXT (different sort order, `typeof` != 'blob'); Postgres takes it as is.
  """
  @spec blob(binary()) :: binary() | {:blob, [byte()]}
  def blob(bin) when is_binary(bin) do
    if dialect() == :sqlite, do: {:blob, :binary.bin_to_list(bin)}, else: bin
  end

  @schemes ["postgres", "postgresql", "file", "libsql", "libsql+replica"]

  @doc "App DB URL schemes `config/1` accepts."
  @spec schemes() :: [String.t()]
  def schemes, do: @schemes

  @doc "The repo module chosen at boot."
  @spec impl() :: module()
  def impl, do: :persistent_term.get({__MODULE__, :impl})

  @doc "SQL dialect family of `repo` (the boot repo by default)."
  @spec dialect(module()) :: :postgres | :sqlite
  def dialect(repo \\ impl()) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres -> :postgres
      Ket.Repo.Lite.Adapter -> :sqlite
    end
  end

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc "Starts the repo chosen by `opts[:url]`; other opts are passed to it."
  def start_link(opts) do
    {url, opts} = Keyword.pop!(opts, :url)
    {repo, repo_opts} = config(url)
    # written once at boot, read on every call
    :persistent_term.put({__MODULE__, :impl}, repo)
    repo.start_link(Keyword.merge(repo_opts, opts))
  end

  @doc "Maps an app DB URL to `{repo_module, repo_opts}`. Errors never echo the URL (it holds secrets)."
  @spec config(String.t()) :: {module(), keyword()}
  def config(url) do
    uri = URI.parse(url)

    case uri.scheme do
      scheme when scheme in ["postgres", "postgresql"] ->
        {PG, pg_opts(url)}

      "file" ->
        {Lite, database: uri.path}

      "libsql" ->
        {Lite, uri: remote_uri(uri), auth_token: param!(uri, "authToken")}

      "libsql+replica" ->
        {Lite,
         database: param!(uri, "path"),
         uri: remote_uri(uri),
         auth_token: param!(uri, "authToken"),
         sync: true}

      scheme ->
        raise ArgumentError, "unsupported app DB URL scheme #{inspect(scheme)}"
    end
  end

  # Parsed here because Ecto's InvalidURLError echoes the whole URL, password included.
  defp pg_opts(url) do
    Ecto.Repo.Supervisor.parse_url(url)
  rescue
    _ -> reraise ArgumentError, "invalid postgres app DB URL (value not shown)", __STACKTRACE__
  end

  # `tls=false`: a self-hosted libsql-server (sqld) on a private network speaks plain HTTP (the setup CLI's managed
  # Turso, 11 §12.3); libSQL clients treat libsql:// as https://
  defp remote_uri(uri) do
    scheme = if URI.decode_query(uri.query || "")["tls"] == "false", do: "http", else: "libsql"
    URI.to_string(%{uri | scheme: scheme, query: nil})
  end

  defp param!(uri, key) do
    case URI.decode_query(uri.query || "") do
      %{^key => value} when value != "" -> value
      _ -> raise ArgumentError, "#{uri.scheme}:// app DB URL needs the #{key} query parameter"
    end
  end

  @after_commit {__MODULE__, :after_commit}

  @doc """
  Runs `fun` once the outermost `transact/2` or `transaction/2` of the calling process commits, or at once outside one.
  It is dropped if that transaction (or the nested one it was registered in) rolls back or raises. For side effects other
  processes or nodes act on (`keys:all` broadcasts), so they never see pre-commit or rolled-back state.

  Callbacks live in the process dictionary and run in registration order. A transaction opened on `impl()` directly, or
  in another process, is not seen: callbacks there run at once.
  """
  @spec after_commit((-> term)) :: :ok
  def after_commit(fun) do
    case Process.get(@after_commit) do
      nil -> fun.()
      funs -> Process.put(@after_commit, [fun | funs])
    end

    :ok
  end

  @doc false
  def transact(fun, opts \\ []), do: with_after_commit(fn -> impl().transact(fun, opts) end)

  @doc false
  def transaction(fun, opts \\ []), do: with_after_commit(fn -> impl().transaction(fun, opts) end)

  @doc """
  Runs `fun` in a SAVEPOINT of the current transaction. A result other than `{:ok, _}` rolls back to the savepoint
  and drops the `after_commit/1` callbacks registered inside it, leaving the outer transaction usable. Ecto has no
  nested rollback (a failing nested `transact` poisons the outer one), and ecto_libsql ignores `mode: :savepoint`.
  """
  def savepoint(fun) do
    with_after_commit(fn ->
      query!("SAVEPOINT ket_sp")

      case fun.() do
        {:ok, _} = ok ->
          query!("RELEASE SAVEPOINT ket_sp")
          ok

        other ->
          query!("ROLLBACK TO SAVEPOINT ket_sp")
          query!("RELEASE SAVEPOINT ket_sp")
          other
      end
    end)
  end

  # Commit = `{:ok, _}` from Ecto (fun, multi). A failed nested call drops only the callbacks it registered.
  defp with_after_commit(run) do
    saved = Process.get(@after_commit)
    if saved == nil, do: Process.put(@after_commit, [])

    result =
      try do
        run.()
      catch
        kind, reason ->
          restore_after_commit(saved)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    cond do
      not match?({:ok, _}, result) ->
        restore_after_commit(saved)

      saved == nil ->
        funs = Process.delete(@after_commit)
        funs |> Enum.reverse() |> Enum.each(& &1.())

      true ->
        :ok
    end

    result
  end

  defp restore_after_commit(nil), do: Process.delete(@after_commit)
  defp restore_after_commit(saved), do: Process.put(@after_commit, saved)
end
