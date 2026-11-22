defmodule Ket.Policies.Jobs.Fit do
  @moduledoc """
  Policy delta fits (05 §8.6.3), queue `rollups`. Args:

    * `%{}` (the cron, daily at 03:53 UTC, after the nightly behavior vectors): queues every `learning`/`active`
      policy with `refit: "daily"` (`Ket.Policies.enqueue_due/0`);
    * `%{"policy_id"}`: one fit (`Ket.Policies.fit_job/1`), also from `policies.fit`.

  A job waiting with the same args absorbs a new one. A failed fit (ClickHouse down) is retried by Oban, up to 3
  attempts; serving keeps the last model meanwhile.
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: [{"53 3 * * *", __MODULE__}]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"policy_id" => id}} = job) do
    # the policies.target hook's rule: a failure fails the fit until its last attempt, which keeps the last target
    case Ket.Policies.fit_job(id,
           attempt: job.attempt,
           fit_id: job.id,
           last_attempt: job.attempt >= job.max_attempts
         ) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("policy #{id}: fit failed (#{e.code})")
        {:error, e.code}
    end
  end

  def perform(%Oban.Job{}), do: Ket.Policies.enqueue_due()
end
