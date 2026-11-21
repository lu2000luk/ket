defmodule Ket.Revenue.Jobs.Import do
  @moduledoc """
  One verified provider delivery (queue `revenue`): normalizes it (`Ket.Revenue.Stripe`, `Ket.Revenue.AppStore`,
  `Ket.Revenue.Play`, the last calling the Play Developer API) and writes it (`Ket.Revenue.Record.write/3`). Inserted
  by the edge before its 202, unique per provider delivery id for 3 days (a redelivery is acknowledged and dropped;
  `event_key` dedupes whatever gets through). A failure (WAL refused, API down) retries with backoff, 10 attempts.
  A deleted or disabled source drops its pending deliveries.
  """
  use Oban.Worker, queue: :revenue, max_attempts: 10

  alias Ket.Revenue
  alias Ket.Revenue.{AppStore, Play, Record, Stripe}

  @unique_s 3 * 86_400

  @doc "Inserts the job for `args` (`source`, `provider`, `payload`, `delivery`)."
  @spec enqueue(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%{delivery: d} = args) when is_binary(d),
    do: args |> new(unique: [keys: [:source, :delivery], period: @unique_s]) |> Oban.insert()

  def enqueue(args), do: args |> new() |> Oban.insert()

  @impl true
  def backoff(%Oban.Job{attempt: n}),
    do: min(trunc(:math.pow(2, n) * 10), 3_600) + :rand.uniform(10)

  @impl true
  def perform(%Oban.Job{args: %{"source" => id, "payload" => payload}}) do
    case Revenue.live_source(id) do
      nil ->
        :ok

      src ->
        with {:ok, n} <- normalize(src, payload) do
          Record.write(src, n, Revenue.settings(src.env_id))
        end
    end
  end

  defp normalize(%{provider: :stripe} = src, p) do
    case Stripe.normalize(src, p) do
      {:error, _} = error -> error
      n -> {:ok, n}
    end
  end

  defp normalize(%{provider: :app_store} = src, p) do
    state = Revenue.subscription_state(src, get_in(p, ["transaction", "originalTransactionId"]))
    {:ok, AppStore.normalize(src, p, state)}
  end

  defp normalize(%{provider: :play} = src, p),
    do: Play.normalize(src, p, &Revenue.subscription_state(src, &1))
end
