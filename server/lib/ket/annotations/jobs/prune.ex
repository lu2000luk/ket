defmodule Ket.Annotations.Jobs.Prune do
  @moduledoc "Daily at 03:47 UTC: deletes automatic annotations past their project's retention (22 §19)."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"47 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _ = Ket.Annotations.prune()
    :ok
  end
end
