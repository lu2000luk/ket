defmodule Ket.Compliance.Jobs.RotateSalts do
  @moduledoc "Deletes cookieless salts older than yesterday (06 §5.3.4: gone after 48 h), every 15 minutes."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 600]

  alias Ket.Compliance.Cookieless

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/15 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job), do: Cookieless.prune()
end
