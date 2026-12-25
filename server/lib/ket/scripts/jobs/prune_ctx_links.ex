defmodule Ket.Scripts.Jobs.PruneCtxLinks do
  @moduledoc """
  Hourly (minute 37): deletes the expired `ctx_url` links of external deliveries and the ctx behind them (12 §5.3),
  which may hold personal data.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 1_800]

  alias Ket.Scripts.External

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"37 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    External.prune_ctx_links()
    :ok
  end
end
