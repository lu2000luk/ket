defmodule Ket.Integrations.Jobs.Heartbeat do
  @moduledoc """
  Reports Ket's health to the `status_target` installs (12 §10.1): every minute, on the jobs role. On the `default`
  queue: a long import on `integrations` must not look like an outage. As in `Ket.AlertRules.Jobs.Evaluate` a tick is
  cut off before the next one and uniqueness covers only waiting jobs: a job orphaned in `executing` by a dead node
  (rescued by Lifeline only after hours) must not stop the reports.
  """
  # shortcut: one push a minute at most; a sub-minute ticker when a monitor needs a shorter heartbeat
  use Oban.Worker,
    queue: :default,
    priority: 0,
    max_attempts: 1,
    unique: [period: 55, states: [:available, :scheduled]]

  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(55)

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.push_heartbeats()
    :ok
  end
end
