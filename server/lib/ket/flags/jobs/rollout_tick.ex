defmodule Ket.Flags.Jobs.RolloutTick do
  @moduledoc """
  The per-minute flag tick (05 §5.1, §5.3): one static `Oban.Cron` entry on the `jobs` leader runs
  `Ket.Flags.Rollouts.tick/1` (rollout plan steps) and `Ket.Flags.Schedules.tick/1` (scheduled changes) in queue
  `default`; one tick at a time (unique while incomplete). Idempotency: the plan's compare-and-set on
  `current_step`, the change's `pending → applied` compare-and-set.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Ket.Flags.{Rollouts, Schedules}

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    now = DateTime.utc_now()
    Rollouts.tick(now)
    Schedules.tick(now)
    :ok
  end
end
