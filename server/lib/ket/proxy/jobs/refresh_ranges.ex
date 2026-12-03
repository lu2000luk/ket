defmodule Ket.Proxy.Jobs.RefreshRanges do
  @moduledoc """
  Daily refresh of the Cloudflare, Fastly and CloudFront ranges (12 §3.2, `Ket.Proxy.Ranges.refresh/1`) when
  `KET_PROXY_RANGES_AUTO_UPDATE` is true (the default). A provider that fails keeps its last good list; the job
  fails (and Oban retries) only when every provider failed.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.Proxy.Ranges

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"29 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    if Ranges.auto_update?() do
      case Ranges.refresh() do
        {:ok, _} -> :ok
        {:error, failed} -> {:error, {:no_ranges, failed}}
      end
    else
      :ok
    end
  end
end
