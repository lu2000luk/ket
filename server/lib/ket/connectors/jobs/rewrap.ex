defmodule Ket.Connectors.Jobs.Rewrap do
  @moduledoc """
  The connector half of the `vault.rewrap` job (01 §13): seals connector credentials still stored as plaintext from
  before the vault, and re-wraps every credential envelope on a non-active keyring key under the active backend
  (`Ket.Connectors.rewrap/1`, batches of 500, until done or a batch makes no progress). Daily at 04:43 UTC, after
  `Ket.Secrets.Jobs.Rewrap`, and on demand (Op `vault.rewrap` queues both); one at a time.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"43 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    r = run(%{rewrapped: 0, sealed: 0, failed: 0, remaining: 0})

    if r.rewrapped + r.sealed + r.failed > 0,
      do:
        Logger.info(
          "vault.rewrap connectors: #{r.rewrapped} rewrapped, #{r.sealed} sealed, #{r.failed} failed, #{r.remaining} left"
        )

    :ok
  end

  @doc "Runs batches until nothing is left or a batch makes no progress; returns the totals."
  def run(acc) do
    r = Ket.Connectors.rewrap(500)

    acc = %{
      rewrapped: acc.rewrapped + r.rewrapped,
      sealed: acc.sealed + r.sealed,
      failed: acc.failed + r.failed,
      remaining: r.remaining
    }

    if r.rewrapped + r.sealed > 0 and r.remaining > 0, do: run(acc), else: acc
  end
end
