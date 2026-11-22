defmodule Ket.AI.Jobs.PruneFiles do
  @moduledoc "Deletes expired AI files (04 §25.6, `Ket.AI.Files.prune/1`), daily at 03:53 UTC."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]
  alias Ket.AI.Files

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"53 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _n} = Files.prune()
    :ok
  end
end
