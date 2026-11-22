defmodule Ket.Experiments.Jobs.Guards do
  @moduledoc """
  Guarded-rollout checks (05 §5.2): every 5 minutes on the `jobs` leader, queue `default`, one run at a time
  (unique while incomplete); `Ket.Experiments.Guards.check_due/1` checks each active plan with guards. A failed
  check is logged and retried by the next run.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Ket.Experiments.Guards

  @doc "The crontab entry: every 5 minutes."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Guards.check_due()
    :ok
  end
end
