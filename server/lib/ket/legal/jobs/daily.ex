defmodule Ket.Legal.Jobs.Daily do
  @moduledoc """
  Daily at 04:47 UTC (22 §12, §13): sends `legal_document.expiring` for documents whose renewal reminder is due,
  announces changed facts of published documents (`Ket.Legal.Refresh`), deletes unconfirmed notice subscribers, and
  re-wraps legal data sealed under a non-active keyring key (`Ket.Legal.Sealed.rewrap/1`; the Op `vault.rewrap`
  queues this job too).
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Ket.Legal.{Refresh, Sealed, Subscribers}

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"47 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    :ok = Ket.Legal.remind(Date.utc_today())
    :ok = Refresh.run()
    Subscribers.prune(DateTime.utc_now())
    r = rewrap(%{rewrapped: 0, failed: 0})

    if r.rewrapped + r.failed > 0,
      do: Logger.info("vault.rewrap legal: #{r.rewrapped} rewrapped, #{r.failed} failed")

    :ok
  end

  defp rewrap(acc) do
    r = Sealed.rewrap()
    acc = %{rewrapped: acc.rewrapped + r.rewrapped, failed: r.failed}
    if r.rewrapped > 0 and r.remaining > 0, do: rewrap(acc), else: acc
  end
end
