defmodule Ket.Backups.Jobs.Tick do
  @moduledoc """
  The backup minute tick (13 §7.2, §7.4, §6.6), one at a time on the queue `default`: seeds the default plan once,
  starts the plans whose `next_run_at` is due (source `schedule`, queued behind a running backup), queues the deep
  verification of the plans whose `next_verify_at` is due, and expires downloadable files and abandoned uploads past
  their TTL. Each fire moves its plan's next time first, matching the old value, so it runs once across nodes.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Ket.Backups.{Lifecycle, Plans, Transfer}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    tick(DateTime.utc_now())
    :ok
  end

  @doc "One tick at `now`; returns `%{runs, verifies, expired, uploads_expired}`."
  @spec tick(DateTime.t()) :: map()
  def tick(now) do
    Plans.seed_default(owner_org())

    runs =
      for plan <- Plans.due(:next_run_at, now), Plans.advance(plan, :next_run_at, now) do
        case Ket.Backups.run_plan(plan, "ket:schedule", source: "schedule", wait: true) do
          {:ok, row} ->
            row.id

          {:error, e} ->
            Logger.warning("scheduled backup of plan #{plan.id} did not start: #{e.message}")
            nil
        end
      end

    verifies =
      for plan <- Plans.due(:next_verify_at, now), Plans.advance(plan, :next_verify_at, now) do
        Lifecycle.deep_verify_plan(plan)
        plan.id
      end

    %{
      runs: Enum.reject(runs, &is_nil/1),
      verifies: verifies,
      expired: Lifecycle.expire_downloads(now),
      uploads_expired: Transfer.expire_uploads(now)
    }
  end

  # instance backups are catalogued under the owner's org: the oldest one
  defp owner_org do
    case Enum.sort_by(Ket.Tenancy.list_orgs(), & &1.inserted_at, DateTime) do
      [org | _] -> org.id
      [] -> nil
    end
  end
end
