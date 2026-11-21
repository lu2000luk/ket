defmodule Ket.Repo.Lite do
  @moduledoc "libSQL/Turso/SQLite-file repo; use through `Ket.Repo`."
  use Ecto.Repo, otp_app: :ket, adapter: Ket.Repo.Lite.Adapter

  # Local-file tuning (01 §5.4). busy_timeout is already 5000 ms in ecto_libsql.
  @impl true
  def init(:supervisor, config) do
    if config[:database] && !config[:uri] do
      # journal_mode persists in the file and needs an exclusive lock: set it once, before the pool opens
      {:ok, state} = EctoLibSql.connect(database: config[:database])
      {:ok, _} = EctoLibSql.Pragma.set_journal_mode(state, :wal)
      EctoLibSql.disconnect([], state)
      {:ok, Keyword.put(config, :after_connect, {__MODULE__, :set_pragmas, []})}
    else
      # Turso remote / embedded replica: WAL and synchronous are not ours to set, foreign keys are
      {:ok, Keyword.put(config, :after_connect, {__MODULE__, :set_foreign_keys, []})}
    end
  end

  def init(_type, config), do: {:ok, config}

  @doc false
  # per connection; SQLite leaves foreign keys off unless asked
  def set_pragmas(conn), do: pragmas(conn, ["foreign_keys = ON", "synchronous = NORMAL"])

  @doc false
  def set_foreign_keys(conn), do: pragmas(conn, ["foreign_keys = ON"])

  defp pragmas(conn, list) do
    for pragma <- list do
      DBConnection.execute!(conn, %EctoLibSql.Query{statement: "PRAGMA " <> pragma}, [])
    end
  end
end
