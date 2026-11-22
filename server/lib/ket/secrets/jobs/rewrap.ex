defmodule Ket.Secrets.Jobs.Rewrap do
  @moduledoc """
  The `vault.rewrap` job (01 §13): erases revoked secret versions (`Ket.Secrets.purge_revoked/0`), then re-wraps
  every value still wrapped by a non-active keyring key under the active backend (`Ket.Secrets.rewrap/1`, batches
  of 500, until done or a batch makes no progress). Daily at 04:41 UTC and on demand (Op `vault.rewrap`); one at a
  time. Rotation: prepend the new key to `KET_ENCRYPTION_KEYS` (or set `KET_KMS_URI`), run it, check
  `vault.status`, then drop the old key.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"41 4 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    purged = Ket.Secrets.purge_revoked()
    r = run(%{rewrapped: 0, failed: 0, remaining: 0})

    # the object data keys of 06 §5.8 are vault envelopes too: same rotation (payload objects untouched)
    dk = Ket.Storage.rewrap_data_keys(10_000)

    if dk.rewrapped + dk.failed > 0,
      do:
        Logger.info(
          "vault.rewrap: #{dk.rewrapped} object data keys rewrapped, #{dk.failed} failed, #{dk.remaining} left"
        )

    if purged + r.rewrapped + r.failed > 0,
      do:
        Logger.info(
          "vault.rewrap: #{r.rewrapped} rewrapped, #{r.failed} failed, #{r.remaining} left, #{purged} revoked versions erased"
        )

    :ok
  end

  @doc "Runs batches until nothing is left or a batch rewraps nothing; returns the totals."
  def run(acc) do
    r = Ket.Secrets.rewrap(500)

    acc = %{
      rewrapped: acc.rewrapped + r.rewrapped,
      failed: acc.failed + r.failed,
      remaining: r.remaining
    }

    if r.rewrapped > 0 and r.remaining > 0, do: run(acc), else: acc
  end
end
