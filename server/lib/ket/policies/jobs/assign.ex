defmodule Ket.Policies.Jobs.Assign do
  @moduledoc """
  Policy assignment runs (05 §8.6.2), queue `rollups`. Args:

    * `%{}` (the cron, hourly at :47, after the incremental behavior vectors at :41): queues every active policy
      (`Ket.Policies.enqueue_assign_due/0`: incremental, or full when its model changed since the last run);
    * `%{"policy_id", "mode"}`: one run (`Ket.Policies.assign_job/2`), also after each fit of an active policy and
      from `policies.assign`.

  A job waiting with the same args absorbs a new one; a run that finds the policy's lock held snoozes a full run
  and drops an incremental one (the next hour covers it). A failed run (ClickHouse or the User Store down) is
  retried, up to 3 attempts; serving keeps the stored assignments meanwhile.
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: [{"47 * * * *", __MODULE__}]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"policy_id" => id} = args} = job) do
    mode = if args["mode"] == "incremental", do: :incremental, else: :full

    # the policies.decide hook's rule: a failure fails the run until its last attempt, where the model's choice stands
    last = job.attempt >= job.max_attempts

    case Ket.Policies.assign_job(id, mode, attempt: job.attempt, last_attempt: last) do
      {:ok, :busy} when mode == :full ->
        {:snooze, 60}

      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("policy #{id}: assignment failed (#{e.code})")
        {:error, e.code}
    end
  end

  def perform(%Oban.Job{}), do: Ket.Policies.enqueue_assign_due()
end
