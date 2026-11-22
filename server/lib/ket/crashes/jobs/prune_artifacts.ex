defmodule Ket.Crashes.Jobs.PruneArtifacts do
  @moduledoc "Debug artifact retention (06 §2.5.4, `Ket.Crashes.Artifacts.prune/1`), daily at 04:13 UTC."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.Crashes.Artifacts

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"13 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _} = Artifacts.prune()
    :ok
  end
end
