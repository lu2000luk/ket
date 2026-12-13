defmodule Ket.Docs.Jobs.Refresh do
  @moduledoc """
  Docs bundle downloads (30 §14.3), queue `default` on the `jobs` role: `%{"bundle_id", "activate", "by"}` runs one
  download `docs.refresh` queued; the daily cron (no args, 04:29 UTC) is the `KET_DOCS_AUTO_REFRESH` check.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 300, fields: [:worker, :args], states: [:available, :scheduled, :executing]]

  alias Ket.Docs.Bundles

  @doc "The `Oban.Cron` entry: daily at 04:29 UTC."
  def cron, do: {"29 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"bundle_id" => id} = args}) do
    case Bundles.run(id, args["activate"] != false, args["by"]) do
      {:ok, _} -> :ok
      # the row records the failure; a retry would download the same bytes again
      {:error, _} -> :ok
    end
  end

  def perform(%Oban.Job{}) do
    Bundles.auto_refresh()
    :ok
  end
end
