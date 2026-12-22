defmodule Ket.Integrations.Jobs.Pull do
  @moduledoc """
  The live pull tick of observability installs (21 §4.2): every minute, starts the due `sync` runs
  (`Ket.Integrations.start_due_pulls/0`). One at a time. While an install polls more often than that (the annotation
  pull, 22 §21, from 15 s), the tick comes back every 15 seconds instead of ending.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.start_due_pulls()
    if Ket.Integrations.fast_pulls?(), do: {:snooze, 15}, else: :ok
  end
end
