defmodule Ket.Scripts.Jobs.PruneCaptures do
  @moduledoc """
  Deletes captured script ctx snapshots once they are 7 days old (03 §14.3) and the expired `ctx_url` links of
  external deliveries (12 §5.3), daily at 03:23 UTC.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  alias Ket.Scripts.{External, Observe}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"23 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    External.prune_ctx_links()
    with {:ok, _n} <- Observe.prune_captures(), do: :ok
  end
end
