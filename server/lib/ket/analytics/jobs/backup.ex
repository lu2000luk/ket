defmodule Ket.Analytics.Jobs.Backup do
  @moduledoc """
  The daily backup of an embedded analytics database (11 §7.2, `Ket.Analytics.backup/1`; DuckDB: a file copy,
  `KET_DUCKDB_BACKUPS` copies kept, 0 = off). A server backend (ClickHouse, Doris) is backed up by its own
  tooling, so on it this is a no-op. Queue `ch_maint`.
  """
  use Oban.Worker, queue: :ch_maint, max_attempts: 3, unique: [period: 3_600]

  @doc "The crontab entry."
  def cron, do: {"43 2 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    keep = Application.get_env(:ket, :boot, [])[:duckdb_backups] || 2

    if keep == 0 or not Ket.Analytics.running?(),
      do: :ok,
      else: with({:ok, _} <- Ket.Analytics.backup(keep: keep), do: :ok)
  end
end
