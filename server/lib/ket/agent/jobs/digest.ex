defmodule Ket.Agent.Jobs.Digest do
  @moduledoc """
  The weekly digest sweep (07 §8.3): hourly at :03 on queue `agent`, every project whose local time is Monday
  08:xx and has digests enabled gets `Ket.Agent.Digests.generate/2` for the 7 days ending that Monday 00:00 local
  (once: the period's row makes the next sweeps skip it).
  """
  use Oban.Worker, queue: :agent, max_attempts: 3, unique: [period: 3000]

  require Logger

  alias Ket.Agent.Digests

  @doc "The crontab entry."
  def cron, do: {"3 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    for {project, period_end} <- Digests.due(DateTime.utc_now()) do
      case Digests.generate(project, period_end: period_end) do
        {:ok, _} -> :ok
        {:error, _} -> Logger.warning("digest of #{project.id} failed")
      end
    end

    :ok
  end
end
