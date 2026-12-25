defmodule Ket.Webhooks.Maintenance do
  @moduledoc """
  Hourly upkeep of the webhook tables (08 §3.3, 03 §10.1), an Oban cron job in queue `webhooks`:

    * **Stuck deliveries**: a delivery stays `pending` when the node running its attempt dies after the row was
      read and before the result was written (Lifeline rescues the job only while it is not discarded). A pending
      delivery untouched for #{div(14 * 3_600, 3_600)} h (longer than the longest retry gap, 10 h, plus Lifeline's
      3 h) and with no incomplete Deliver job has lost it: when the last attempt was the one that died (`attempts`
      records completed attempts, so 7 of 8) it is
      `failed` with `error: "delivery attempt lost"`, else it gets a new Deliver job. A delivery whose job is
      still queued (a backlog) is left alone.
    * **Pruning**: outbound deliveries and incoming delivery log rows older than
      `KET_WEBHOOK_DELIVERY_RETENTION_DAYS` (default 30) are deleted in batches of
      #{10_000}, until a batch comes back short or the run has spent 5 minutes.
    * **Retired secrets**: a `previous_secret` past its `previous_expires_at` (the 24 h rotation window) is
      nulled on outbound and incoming endpoints.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Ket.{Repo, Webhooks}
  alias Ket.Webhooks.{Deliver, Delivery, Endpoint, Incoming, IncomingDelivery}

  @stuck_s 14 * 3_600
  @batch 10_000
  @budget_ms 5 * 60_000
  @max_attempts length(Deliver.schedule()) + 1

  @doc "The crontab entry: minute 17 of every hour."
  def cron, do: {"17 * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    run(DateTime.utc_now())
    :ok
  end

  @doc false
  # `%{requeued, failed, pruned}` at time `now`, pruning in batches of `batch` rows
  def run(now, batch \\ @batch) do
    stuck = DateTime.add(now, -@stuck_s)

    rows =
      Repo.all(
        from d in Delivery,
          where: d.status == :pending and d.updated_at < ^stuck,
          order_by: d.updated_at,
          limit: 1000
      )

    orphaned = Enum.reject(rows, &Repo.exists?(Webhooks.live_jobs(&1.id)))
    {lost, retry} = Enum.split_with(orphaned, &(&1.attempts >= @max_attempts - 1))

    for d <- retry do
      d |> Ecto.Changeset.change(updated_at: now) |> Repo.update!()
      Webhooks.requeue(d)
    end

    for d <- lost do
      d
      |> Ecto.Changeset.change(status: :failed, error: "delivery attempt lost", updated_at: now)
      |> Repo.update!()
    end

    cutoff = DateTime.add(now, -Ket.Config.setting(:webhook_delivery_retention_days), :day)
    deadline = System.monotonic_time(:millisecond) + @budget_ms

    pruned =
      prune(Delivery, cutoff, batch, deadline) + prune(IncomingDelivery, cutoff, batch, deadline)

    retired = retire_secrets(Endpoint, now) + retire_secrets(Incoming, now)
    %{requeued: length(retry), failed: length(lost), pruned: pruned, retired: retired}
  end

  # a previous secret past its rotation window is never used again: do not keep it in the table
  defp retire_secrets(schema, now) do
    {n, _} =
      Repo.update_all(
        from(x in schema, where: not is_nil(x.previous_secret) and x.previous_expires_at <= ^now),
        set: [previous_secret: nil, previous_expires_at: nil]
      )

    n
  end

  # batches until one is short or the budget is spent (a busy table writes more than one batch an hour)
  defp prune(schema, cutoff, batch, deadline) do
    ids = from(x in schema, where: x.inserted_at < ^cutoff, select: x.id, limit: ^batch)
    {n, _} = Repo.delete_all(from(x in schema, where: x.id in subquery(ids)))

    if n < batch or System.monotonic_time(:millisecond) >= deadline,
      do: n,
      else: n + prune(schema, cutoff, batch, deadline)
  end
end
