defmodule Ket.Webhooks.Maintenance do
  @moduledoc """
  Hourly upkeep of the webhook tables (08 §3.3, 03 §10.1), an Oban cron job in queue `webhooks`:

    * **Stuck deliveries**: a delivery stays `pending` when the node running its attempt dies after the row was
      read and before the result was written (Lifeline rescues the job only while it is not discarded). A pending
      delivery untouched for #{div(14 * 3_600, 3_600)} h (longer than the longest retry gap, 10 h, plus Lifeline's
      3 h) has lost its job: with attempts left it gets a new Deliver job (unique per delivery while one is queued),
      else it is `failed` with `error: "delivery attempt lost"`.
    * **Pruning**: outbound deliveries and incoming delivery log rows older than 30 days are deleted, at most
      #{10_000} per table and run.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Ket.{Repo, Webhooks}
  alias Ket.Webhooks.{Deliver, Delivery, IncomingDelivery}

  @stuck_s 14 * 3_600
  @keep_s 30 * 86_400
  @batch 10_000
  @max_attempts length(Deliver.schedule()) + 1

  @doc "The crontab entry: minute 17 of every hour."
  def cron, do: {"17 * * * *", __MODULE__}

  @impl true
  def perform(%Oban.Job{}) do
    run(DateTime.utc_now())
    :ok
  end

  @doc false
  # `%{requeued, failed, pruned}` at time `now`
  def run(now) do
    stuck = DateTime.add(now, -@stuck_s)

    rows =
      Repo.all(
        from d in Delivery,
          where: d.status == :pending and d.updated_at < ^stuck,
          order_by: d.updated_at,
          limit: 1000
      )

    {lost, retry} = Enum.split_with(rows, &(&1.attempts >= @max_attempts))

    for d <- retry do
      d |> Ecto.Changeset.change(updated_at: now) |> Repo.update!()
      Webhooks.requeue(d)
    end

    for d <- lost do
      d
      |> Ecto.Changeset.change(status: :failed, error: "delivery attempt lost", updated_at: now)
      |> Repo.update!()
    end

    cutoff = DateTime.add(now, -@keep_s)
    pruned = prune(Delivery, cutoff) + prune(IncomingDelivery, cutoff)
    %{requeued: length(retry), failed: length(lost), pruned: pruned}
  end

  defp prune(schema, cutoff) do
    ids = from(x in schema, where: x.inserted_at < ^cutoff, select: x.id, limit: @batch)
    {n, _} = Repo.delete_all(from(x in schema, where: x.id in subquery(ids)))
    n
  end
end
