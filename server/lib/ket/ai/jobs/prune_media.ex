defmodule Ket.AI.Jobs.PruneMedia do
  @moduledoc """
  Deletes stored AI media outputs (04 §24.8) past their env's `media_retention_days`, daily at 03:51 UTC
  (`Ket.AI.Media.prune/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.AI.Media

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"51 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _n} = Media.prune()
    :ok
  end
end
