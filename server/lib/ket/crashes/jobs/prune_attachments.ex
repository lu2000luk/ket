defmodule Ket.Crashes.Jobs.PruneAttachments do
  @moduledoc """
  Deletes stored crash attachments and crash dumps past the `attachments` retention (30 days, 06 §2.8), daily at
  03:41 UTC (`Ket.Crashes.Attachments.prune/1`). Occurrences keep their own 90-day-or-longer retention; an
  attachment link of an older crash is then `not_found`.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3600]

  alias Ket.Crashes.Attachments

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"41 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _n} = Attachments.prune()
    :ok
  end
end
