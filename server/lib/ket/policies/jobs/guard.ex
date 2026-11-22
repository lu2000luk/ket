defmodule Ket.Policies.Jobs.Guard do
  @moduledoc """
  Policy guardrail checks (05 §8.6.5), queue `rollups`. Args:

    * `%{}` (the cron, hourly at :17): queues every `learning`/`active` policy with an experiment
      (`Ket.Policies.enqueue_check_due/0`);
    * `%{"policy_id"}`: one check (`Ket.Policies.check_job/1`): the policy's experiment is analyzed and the policy
      halted on harm.

  A job waiting with the same args absorbs a new one. A failed analysis (ClickHouse down) is retried, up to 3
  attempts; the policy keeps serving meanwhile.
  """
  use Oban.Worker,
    queue: :rollups,
    max_attempts: 3,
    unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: [{"17 * * * *", __MODULE__}]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"policy_id" => id}}) do
    case Ket.Policies.check_job(id) do
      {:ok, _} ->
        :ok

      # halted, paused or restarted meanwhile: nothing to check
      {:error, %{code: :conflict}} ->
        :ok

      {:error, e} ->
        Logger.warning("policy #{id}: guardrail check failed (#{e.code})")
        {:error, e.code}
    end
  end

  def perform(%Oban.Job{}), do: Ket.Policies.enqueue_check_due()
end
