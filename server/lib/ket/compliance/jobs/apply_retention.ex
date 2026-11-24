defmodule Ket.Compliance.Jobs.ApplyRetention do
  @moduledoc """
  06 §5.5.2: deletes existing data past a shortened policy. With `{"env_id", "kind"}` args (scheduled by
  `Ket.Compliance.Retention.put/3` at the next 02:30 UTC window, at most one pending per env and kind) it applies
  that kind's current policy; the daily cron run (`{"sweep" => true}`) enforces policies shorter than a fixed table
  TTL and expires the per-user rollups. Retries back off up to an hour for about a day, so a ClickHouse outage at
  the window does not drop a shortened policy.
  """
  use Oban.Worker,
    queue: :ch_maint,
    max_attempts: 30,
    # "sweep" keeps the cron job and targeted jobs from de-duplicating against each other
    unique: [
      period: :infinity,
      keys: [:env_id, :kind, :sweep],
      states: [:available, :scheduled, :retryable]
    ]

  alias Ket.Compliance.Retention.Stores

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"31 2 * * *", __MODULE__, args: %{"sweep" => true}}

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(60 * Integer.pow(2, attempt), 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"env_id" => env_id, "kind" => kind}}) do
    with {:ok, _} <- Stores.apply_policy(env_id, kind), do: :ok
  end

  def perform(_job) do
    with {:ok, _} <- Stores.apply_fixed(), do: Stores.sweep_rollups()
  end
end
