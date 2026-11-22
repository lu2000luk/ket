defmodule Ket.Experiments.Jobs.Analyze do
  @moduledoc """
  Experiment analyses (05 §8.3), queue `rollups`. Args:

    * `%{}` (the cron, minute 29 of every hour): queues every running experiment that is due (hourly, daily after
      14 days; `Ket.Experiments.enqueue_due/1`);
    * `%{"experiment_id"}`: one analysis (`Ket.Experiments.analyze_job/1`).

  A job waiting with the same args absorbs a new one, so a slow analysis is skipped rather than queued twice.
  Failures are logged; the next cron run is the retry.
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: [{"29 * * * *", __MODULE__}]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"experiment_id" => id}}) do
    case Ket.Experiments.analyze_job(id) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("experiment #{id}: analysis failed (#{e.code})")
        {:error, e.code}
    end
  end

  def perform(%Oban.Job{}), do: Ket.Experiments.enqueue_due()
end
