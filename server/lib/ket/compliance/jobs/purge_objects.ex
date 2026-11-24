defmodule Ket.Compliance.Jobs.PurgeObjects do
  @moduledoc """
  06 §5.5.2: deletes the objects whose `object_refs` row is past its `retention_days`, daily at 03:13 UTC
  (`Ket.Compliance.ObjectRefs.purge_expired/1`); the refs expire by their own TTL a week later.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  alias Ket.Compliance.ObjectRefs

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"13 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _} <- ObjectRefs.purge_expired(), do: :ok
  end
end
