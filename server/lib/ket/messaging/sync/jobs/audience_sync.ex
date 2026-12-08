defmodule Ket.Messaging.Sync.Jobs.AudienceSync do
  @moduledoc """
  CRM sync runs (05 §14.3 `Ket.Messaging.Jobs.AudienceSync`), queue `audience_sync`. Args:

    * `%{}` (the 15-minute tick): one job per due sync (`Ket.Messaging.Sync.enqueue_due/1`);
    * `%{"sync_id"}`: one run (schedule, `audiences.run_sync`);
    * `%{"sync_id", "dsr" => true}`: only the DSR removals, queued when a data subject request erased users.

  Unique per (sync, dsr) while waiting or running, so two nodes never run the same sync at once and a queued run
  absorbs a new request. Failures are recorded on the sync (`last_result`, `failure_streak`); the next schedule is
  the retry.
  """
  use Oban.Worker,
    queue: :audience_sync,
    max_attempts: 1,
    unique: [
      period: :infinity,
      keys: [:sync_id, :dsr],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Ket.Messaging.Sync

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(6)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"sync_id" => id} = args}) do
    case Sync.run(id, dsr_only: args["dsr"] == true) do
      {:ok, _} -> :ok
      {:error, e} -> {:cancel, e.message}
    end
  end

  def perform(%Oban.Job{}), do: Sync.enqueue_due()
end
