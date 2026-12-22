defmodule Ket.Jobs.Prune do
  @moduledoc """
  Oban job retention (01 §7.5): `completed` and `cancelled` jobs older than 7 days, `discarded` ones (dead letters)
  older than `KET_JOB_HISTORY_RETENTION_DAYS` (default 30), at most #{10_000} per state and run, every hour (queue `default`). It replaces
  `Oban.Plugins.Pruner`, whose single `max_age` cannot keep dead letters longer than finished jobs.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  @finished_days 7
  @batch 10_000

  @doc "The crontab entry: minute 11 of every hour."
  def cron, do: {"11 * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    run(DateTime.utc_now())
    :ok
  end

  @doc false
  # the number of deleted jobs at time `now`
  def run(now) do
    days = Ket.Config.setting(:job_history_retention_days)
    finished = DateTime.add(now, -min(@finished_days, days), :day)
    discarded = DateTime.add(now, -days, :day)

    # literal states: on Postgres the column is the oban_job_state enum, which a text parameter does not compare to
    delete(from(j in Oban.Job, where: j.state == "completed" and j.completed_at < ^finished)) +
      delete(from(j in Oban.Job, where: j.state == "cancelled" and j.cancelled_at < ^finished)) +
      delete(from(j in Oban.Job, where: j.state == "discarded" and j.discarded_at < ^discarded))
  end

  defp delete(q) do
    ids = from(j in q, select: j.id, limit: @batch)
    {n, _} = Ket.Repo.delete_all(from(j in Oban.Job, where: j.id in subquery(ids)))
    n
  end
end
