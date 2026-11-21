defmodule Ket.Webhooks.Deliver do
  @moduledoc "Sends one delivery (`Ket.Webhooks`): signed POST, retries on the 08 §3.3 schedule, auto-disable."

  # retry delays in seconds after attempt 1, 2, ...: +5 s, +5 m, +30 m, +2 h, +5 h, +10 h, +10 h (about 27 h)
  @schedule [5, 300, 1_800, 7_200, 18_000, 36_000, 36_000]
  @disable_after_days 5

  use Oban.Worker, queue: :webhooks, max_attempts: length(@schedule) + 1

  import Ecto.Query, only: [from: 2]

  alias Ket.{Repo, Webhooks}
  alias Ket.Webhooks.{Delivery, Endpoint}

  @doc "The retry delays in seconds."
  def schedule, do: @schedule

  @impl true
  def backoff(%Oban.Job{attempt: attempt}),
    do: Enum.at(@schedule, attempt - 1, List.last(@schedule))

  @impl true
  def timeout(_job), do: 15_000

  @impl true
  def perform(%Oban.Job{args: %{"delivery_id" => id}} = job) do
    with %Delivery{status: :pending} = d <- Repo.get(Delivery, id),
         %Endpoint{} = e <- Repo.get(Endpoint, d.endpoint_id) do
      if e.enabled and is_nil(e.deleted_at),
        do: attempt(d, e, job),
        else:
          finish(d, job, :failed, %{error: "endpoint disabled"}, {:cancel, :endpoint_disabled})
    else
      _ -> :ok
    end
  end

  defp attempt(d, e, job) do
    ts = System.os_time(:second)

    headers = [
      {"content-type", "application/json"},
      {"user-agent", "Ket-Webhooks/1"},
      {"webhook-id", d.id},
      {"webhook-timestamp", Integer.to_string(ts)},
      {"webhook-signature", Webhooks.sign(e.secret, d.id, ts, d.body)}
    ]

    case Ket.Egress.request("POST", e.url, headers, d.body, egress_opts()) do
      {:ok, %{status: status} = r} when status in 200..299 ->
        Repo.update_all(endpoint(e), set: [failing_since: nil])
        finish(d, job, :succeeded, response(r), :ok)

      {:ok, %{status: status} = r} ->
        failed(d, e, job, Map.put(response(r), :error, "http #{status}"), false)

      {:error, {:blocked, reason}} ->
        failed(d, e, job, %{error: "egress blocked: #{reason} address"}, true)

      {:error, reason} ->
        failed(d, e, job, %{error: reason(reason)}, false)
    end
  end

  defp failed(d, e, job, fields, permanent?) do
    now = DateTime.utc_now()
    since = e.failing_since || now
    if is_nil(e.failing_since), do: Repo.update_all(endpoint(e), set: [failing_since: now])

    cond do
      DateTime.diff(now, since, :day) >= @disable_after_days ->
        reason = "failing for #{@disable_after_days} days"

        Repo.update_all(endpoint(e),
          set: [enabled: false, disabled_reason: reason, updated_at: now]
        )

        finish(d, job, :failed, fields, {:cancel, :endpoint_disabled})

      permanent? ->
        finish(d, job, :failed, fields, {:cancel, fields.error})

      job.attempt >= job.max_attempts ->
        finish(d, job, :failed, fields, {:error, fields.error})

      true ->
        finish(d, job, :pending, fields, {:error, fields.error})
    end
  end

  defp endpoint(e), do: from(x in Endpoint, where: x.id == ^e.id)

  defp finish(d, job, status, fields, result) do
    attempt = %{status: status, attempts: job.attempt, last_attempt_at: DateTime.utc_now()}

    d
    |> Ecto.Changeset.change(
      %{response_status: nil, response_body: nil, error: nil}
      |> Map.merge(fields)
      |> Map.merge(attempt)
    )
    |> Repo.update!()

    result
  end

  defp response(%{status: status, body: body}),
    do: %{response_status: status, response_body: snippet(body)}

  # a text column takes valid UTF-8 without NUL only
  defp snippet(body) do
    if String.valid?(body), do: body |> String.slice(0, 1024) |> String.replace(<<0>>, "")
  end

  defp reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason(reason), do: inspect(reason, limit: 5, printable_limit: 100)

  defp egress_opts do
    boot = Application.get_env(:ket, :boot, [])

    [
      timeout: 10_000,
      allow_private: Keyword.get(boot, :webhooks_allow_private_network, false),
      allow_hosts: Keyword.get(Application.get_env(:ket, Webhooks, []), :allow_hosts, [])
    ]
  end
end
