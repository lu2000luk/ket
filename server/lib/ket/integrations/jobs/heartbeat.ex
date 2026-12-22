defmodule Ket.Integrations.Jobs.Heartbeat do
  @moduledoc """
  Reports Ket's health to the `status_target` installs (12 §10.1): every minute, on the jobs role. On the `default`
  queue: a long import on `integrations` must not look like an outage.
  """
  # shortcut: one push a minute at most; a sub-minute ticker when a monitor needs a shorter heartbeat
  use Oban.Worker,
    queue: :default,
    priority: 0,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.push_heartbeats()
    :ok
  end
end
