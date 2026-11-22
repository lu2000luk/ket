defmodule Ket.AI.Jobs.VideoSweep do
  @moduledoc """
  Every minute: re-enqueues the poll of open video jobs whose next poll is over a minute late, so a job survives the
  node that polled it (04 §24.4, `Ket.AI.Videos.sweep/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 50]

  alias Ket.AI.Videos

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"* * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _n} = Videos.sweep()
    :ok
  end
end
