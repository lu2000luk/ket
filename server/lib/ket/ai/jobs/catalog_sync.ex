defmodule Ket.AI.Jobs.CatalogSync do
  @moduledoc """
  The daily model catalog sync (04 §6.1): `Ket.AI.Catalog.sync/1` from OpenRouter's public models list, only while
  `KET_AI_CATALOG_SYNC=true` (the default; air-gapped installs set it to `false` and live on the shipped catalog
  plus overrides). A failed fetch is retried by Oban; the stored catalog stays as it was.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.AI.Catalog

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"37 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    if Catalog.sync_enabled?() do
      case Catalog.sync() do
        {:ok, _} -> :ok
        {:error, e} -> {:error, e.message}
      end
    else
      :ok
    end
  end
end
