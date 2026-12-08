defmodule Ket.Messaging.Sync.Jobs.AudienceSync do
  @moduledoc """
  CRM sync runs (05 §14.3 `Ket.Messaging.Jobs.AudienceSync`), queue `audience_sync`. Args:

    * `%{}` (the 15-minute tick): one job per due sync (`Ket.Messaging.Sync.enqueue_due/1`);
    * `%{"sync_id"}`: one run (schedule, `audiences.run_sync`);
    * `%{"sync_id", "dsr" => true}`: only the DSR removals, queued when a data subject request erased users.

  Unique per sync while waiting or running (DSR-only and regular runs alike), so two runs of a sync never overlap
  and a queued or running job absorbs a new request: every regular run does the DSR pass at its start and end.
  shortcut: rows erased after a running job's last DSR pass wait for the next run (tombstoned, never re-added);
  add a per-sync advisory lock if that delay matters for manual syncs. Failures are recorded on the sync (`last_result`, `failure_streak`); the next schedule is
  the retry.
  """
  use Oban.Worker,
    queue: :audience_sync,
    max_attempts: 1,
    unique: [
      period: :infinity,
      keys: [:sync_id],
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
