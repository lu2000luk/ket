defmodule Ket.DataRequests.Jobs.Sweep do
  @moduledoc """
  Hourly (minute 41): unconfirmed submissions expire and the retention of 14 §20 applies
  (`Ket.DataRequests.Submissions.expire/1`, `purge/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 1_800]

  alias Ket.DataRequests.Submissions

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"41 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Submissions.expire()
    Submissions.purge()
    :ok
  end
end
