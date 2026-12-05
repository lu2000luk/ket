defmodule Ket.Backups.Jobs.Reap do
  @moduledoc "Every 5 min: `Ket.Backups.reap/0` fails runs that died and lifts their freeze and GC hold."
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 240]

  @doc "The crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Backups.reap()
    :ok
  end
end
