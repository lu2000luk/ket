defmodule Ket.Integrations.Jobs.Pull do
  @moduledoc """
  The live pull tick of observability installs (21 §4.2): every minute, starts the due `sync` runs
  (`Ket.Integrations.start_due_pulls/0`). One at a time.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  # shortcut: interval_s under 60 is pulled once a minute; a sub-minute ticker when someone needs it
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Ket.Integrations.start_due_pulls()
    :ok
  end
end
