defmodule Ket.Feedback.Jobs.FormPoll do
  @moduledoc """
  The form platform poll (14 §10.3): every 5 minutes, starts an import run per (integration, env) of the linked
  surveys whose platform interval has passed (`Ket.Feedback.Imports.poll_due/1`). One at a time.
  """
  alias Ket.Feedback.Imports

  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Imports.poll_due()
    :ok
  end
end
