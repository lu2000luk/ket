defmodule Ket.Compliance.Jobs.PurgeAppData do
  @moduledoc """
  06 §5.5.2: deletes app-DB rows past retention (audit entries; inactive users' User Store keys, shard state and
  computed values where the env set `user_kv` / `computed`), daily at 03:23 UTC
  (`Ket.Compliance.Retention.Stores.purge_app_data/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  alias Ket.Compliance.Retention.Stores

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"23 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _} <- Stores.purge_app_data(), do: :ok
  end
end
