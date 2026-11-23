defmodule Ket.Compliance.Jobs.PhysicalPurge do
  @moduledoc """
  06 §5.6.3 weekly: `APPLY DELETED MASK` per partition with lightweight-deleted rows of the DSR stores' tables,
  then completes the requests erased before the run (`Ket.Compliance.DSR.physical_purge/1`). Queue `ch_maint`,
  Sunday 04:07 UTC (off-peak).
  """
  use Oban.Worker, queue: :ch_maint, max_attempts: 5

  alias Ket.Compliance.DSR

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"7 4 * * 0", __MODULE__}

  # one partition at a time, each waited for: a big table can take long
  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(6)

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _} <- DSR.physical_purge(), do: :ok
  end
end
