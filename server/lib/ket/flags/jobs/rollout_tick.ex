defmodule Ket.Flags.Jobs.RolloutTick do
  @moduledoc """
  The per-minute rollout plan tick (05 §5.1): one static `Oban.Cron` entry on the `jobs` leader runs
  `Ket.Flags.Rollouts.tick/1` in queue `default`; one tick at a time (unique while incomplete). Idempotency per step
  is the plan's compare-and-set on `current_step`.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Ket.Flags.Rollouts

  @doc "The crontab entry: every minute."
  def cron, do: {"* * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    Rollouts.tick(DateTime.utc_now())
    :ok
  end
end
