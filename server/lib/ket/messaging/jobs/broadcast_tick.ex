defmodule Ket.Messaging.Jobs.BroadcastTick do
  @moduledoc """
  The per-minute broadcast scheduler (05 §11.2, 01 §7.5 pattern; queue `messaging`): starts every live broadcast
  whose `next_run_at` is due (`Ket.Messaging.Broadcasts.tick/1`).
  """
  use Oban.Worker,
    queue: :messaging,
    max_attempts: 3,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  alias Ket.Messaging.Broadcasts

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Broadcasts.tick()
    :ok
  end
end
