defmodule Ket.Messaging.Jobs.Deliver do
  @moduledoc """
  Steps 11–12 of the send pipeline (05 §11.3) for one `queued` or `deferred` delivery: a deferred or retried
  delivery re-runs consent, topic and suppression (`Ket.Messaging.Send.recheck/1`; blocked: `suppressed`), a
  cap-deferred delivery
  re-checks its caps (still capped: snoozed until they allow), the connection's `rate_per_s` token bucket (empty:
  snoozed), then `Ket.Messaging.Channels.send/3`. `sent` stores the provider message id and drops the message body;
  a retryable failure (429, 5xx, transport) is retried with backoff up to 5 attempts, then `failed:provider_error`;
  a rejection is `failed:provider_rejected` at once. A failure releases the frequency-cap reservation. A script
  provider (05 §11.4.1) may report the send's cost (`cost_micros`) and ask for the recipient's suppression with a
  rejection (`hard_bounce` or `invalid`).
  """
  use Oban.Worker, queue: :messaging, max_attempts: 5

  require Logger

  alias Ket.Ingest.RateLimit

  alias Ket.Messaging.{
    Caps,
    Channels,
    Connections,
    Deliveries,
    Delivery,
    Send,
    Settings,
    Suppressions
  }

  # retry delays in seconds after attempt 1, 2, …
  @schedule [10, 60, 300, 1_800]

  @impl true
  def backoff(%Oban.Job{attempt: attempt}),
    do: Enum.at(@schedule, attempt - 1, List.last(@schedule))

  @impl true
  def timeout(_job), do: 60_000

  @impl true
  def perform(%Oban.Job{args: %{"delivery_id" => id}} = job) do
    case Ket.Repo.get(Delivery, id) do
      %Delivery{status: s} = d when s in ["queued", "deferred"] -> run(d, job)
      _ -> :ok
    end
  end

  defp run(d, job) do
    with :ok <- recheck(d, job),
         {:ok, d} <- recheck_cap(d),
         {:ok, c} <- connection(d),
         :ok <- rate(c),
         {:ok, secrets} <- Connections.secrets(c) do
      msg =
        (d.message || %{})
        |> Map.merge(%{
          "delivery_id" => d.id,
          "user_id" => d.user_id,
          "channel" => d.channel,
          "category" => d.category,
          "topic" => d.topic
        })

      result(d, Channels.send(c, secrets, msg), job)
    else
      {:snooze, _} = snooze -> snooze
      {:suppressed, reason} -> suppress(d, reason)
      {:failed, reason} -> fail(d, reason)
      {:error, %Ket.Error{} = e} -> retry(d, e.message, job)
    end
  end

  # consent, topic and suppression list again for a send that waited (deferred) or is retried
  defp recheck(%Delivery{status: "deferred"} = d, _job), do: Send.recheck(d)
  defp recheck(d, %{attempt: a}) when a > 1, do: Send.recheck(d)
  defp recheck(_d, _job), do: :ok

  defp suppress(d, reason) do
    release(d)
    Deliveries.transition(d, "suppressed", reason, %{message: nil})
    :ok
  end

  defp recheck_cap(%Delivery{status: "deferred", reason: "cap"} = d) do
    settings = d.env_id |> Ket.Tenancy.get_environment() |> Settings.get()
    now_ms = System.os_time(:millisecond)

    case Caps.check_and_reserve(d.env_id, d.user_id, d.channel, d.category, settings["caps"],
           now_ms: now_ms,
           idem: "#{d.id}:#{now_ms}"
         ) do
      :ok ->
        {:ok,
         Deliveries.transition(d, "queued", nil, %{
           message: Map.put(d.message || %{}, "cap_at", now_ms)
         })}

      {:capped, at} ->
        {:snooze, max(div(at - now_ms, 1000), 1)}

      {:error, _} ->
        {:snooze, 60}
    end
  end

  defp recheck_cap(d), do: {:ok, d}

  defp connection(d) do
    case Connections.fetch(d.connection_id) do
      {:ok, c} -> {:ok, c}
      {:error, _} -> {:failed, "connection_removed"}
    end
  end

  defp rate(%{config: %{"rate_per_s" => r}} = c) when is_number(r) and r > 0 do
    case RateLimit.check_local({:messaging, c.id}, r, max(ceil(r), 1)) do
      :ok -> :ok
      {:error, s} -> {:snooze, s}
    end
  end

  defp rate(_c), do: :ok

  defp result(d, {:ok, pid}, job), do: result(d, {:ok, pid, %{}}, job)

  defp result(d, {:ok, pid, extra}, job) do
    Deliveries.transition(
      d,
      "sent",
      nil,
      Map.merge(Map.take(extra, [:cost_micros]), %{
        provider_message_id: pid,
        sent_at: DateTime.utc_now(),
        attempts: job.attempt,
        message: nil
      })
    )

    :ok
  end

  defp result(d, {:retry, reason}, job), do: retry(d, reason, job)
  defp result(d, {:rejected, reason}, _job), do: fail(d, "provider_rejected", reason)

  defp result(d, {:rejected, reason, suppress}, job) do
    if d.channel == "email" and is_binary(d.address_hash),
      do: Suppressions.add(d.env_id, "email", {:hash, d.address_hash}, suppress)

    result(d, {:rejected, reason}, job)
  end

  defp retry(d, reason, %{attempt: a, max_attempts: max}) when a >= max,
    do: fail(d, "provider_error", reason)

  defp retry(d, reason, job) do
    d |> Ecto.Changeset.change(attempts: job.attempt) |> Ket.Repo.update!()
    {:error, reason}
  end

  defp fail(d, reason, detail \\ nil) do
    if detail, do: Logger.info("messaging: delivery #{d.id} failed: #{detail}")
    release(d)
    Deliveries.transition(d, "failed", reason, %{message: nil})
    :ok
  end

  defp release(%Delivery{message: %{"cap_at" => at}} = d) when is_integer(at),
    do: Caps.release(d.env_id, d.user_id, d.channel, d.category, at)

  defp release(_d), do: :ok
end
