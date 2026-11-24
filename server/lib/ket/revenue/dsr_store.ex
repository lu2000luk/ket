defmodule Ket.Revenue.DSRStore do
  @moduledoc """
  DSR store `app:revenue` (06 §5.6.2): the links between the person's app user ids and billing-provider customers
  and subscriptions. Erasure clears `app_user_id` (the billing records stay: they are the install's financial
  records, and without the link they name no person); the revenue events are `ch:revenue_events`.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Repo
  alias Ket.Revenue.{Customer, Source, Subscription}

  @impl true
  def name, do: "app:revenue"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(revenue_customers revenue_subscriptions)

  @impl true
  def export(%Subject{} = s, sink) do
    cs =
      for c <- Repo.all(customers(s)),
          do: Map.take(c, ~w(customer_id app_user_id country origin)a)

    subs =
      for x <- Repo.all(subscriptions(s)),
          do:
            Map.take(
              x,
              ~w(customer_id app_user_id product plan currency mrr_micros status is_trial)a
            )

    :ok = ExportSink.write(sink, "app:revenue.customers", cs)
    :ok = ExportSink.write(sink, "app:revenue.subscriptions", subs)
    {:ok, length(cs) + length(subs)}
  end

  @impl true
  def erase(subjects, _opts) do
    {:ok,
     Enum.sum_by(subjects, fn s ->
       {a, _} = Repo.update_all(customers(s), set: [app_user_id: nil])
       {b, _} = Repo.update_all(subscriptions(s), set: [app_user_id: nil])
       a + b
     end)}
  end

  @impl true
  def verify(s, _opts),
    do: {:ok, Repo.aggregate(customers(s), :count) + Repo.aggregate(subscriptions(s), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp customers(s),
    do: from(c in Customer, where: c.env_id == ^s.env_id and c.app_user_id in ^s.app_user_ids)

  defp subscriptions(s) do
    sources = from(x in Source, where: x.env_id == ^s.env_id, select: x.id)

    from(x in Subscription,
      where: x.source_id in subquery(sources) and x.app_user_id in ^s.app_user_ids
    )
  end
end
