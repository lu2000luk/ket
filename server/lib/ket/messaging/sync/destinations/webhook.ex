defmodule Ket.Messaging.Sync.Destinations.Webhook do
  @moduledoc """
  Destination `webhook` (generic reverse-ETL, 05 §14.3): `POST config.url` of

      {"sync": "asy_…", "run": "<run id>", "destination": "sdn_…", "membership": {…}, "on_exit": "unset",
       "adds": [{"match", "user_id", "props"}], "updates": [...], "removes": [{"match", "user_id", "action", "dsr"}]}

  at most 500 records per request, signed like every Ket webhook (Standard Webhooks: `webhook-id`,
  `webhook-timestamp`, `webhook-signature` with `secrets.signing_secret`, `whsec_…`; generated when not given).
  `action` is `unset` (left the cohort) or `delete` (`on_exit: delete`, or a DSR erasure with `dsr: true`). A 2xx
  answer accepts the batch, except users the receiver lists in `{"failed": [{"user_id", "error"}]}`; any other
  answer fails it and the records are retried on the next run. The receiver keys on `match`, which Ket keeps as the
  record's remote id.

  As built: sent synchronously by the sync run (signed with `Ket.Webhooks.sign/4`), not through the
  `Ket.Webhooks.Deliver` queue: only records the receiver accepted may enter the synced state.
  """
  @behaviour Ket.Messaging.Sync.Destination

  alias Ket.Messaging.Sync.{Destination, HTTP}

  @impl true
  def validate(config, secrets) do
    with :ok <- Destination.check_common(config) do
      cond do
        not Destination.url?(config["url"]) ->
          {:error, "config.url must be an http(s) URL"}

        not secret?(secrets["signing_secret"]) ->
          {:error, "secrets.signing_secret must be whsec_<base64>"}

        true ->
          :ok
      end
    end
  end

  defp secret?("whsec_" <> b64), do: match?({:ok, <<_, _::binary>>}, Base.decode64(b64))
  defp secret?(_), do: false

  @doc "A new signing secret."
  def new_secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  @impl true
  def modes, do: ["property", "list", "tag"]

  @impl true
  def batch_size, do: 500

  @impl true
  def default_rate, do: 10

  @impl true
  def connect(d, secrets) do
    {:ok,
     %{
       id: d.id,
       url: d.config["url"],
       secret: secrets["signing_secret"],
       rate: d.config["rate_per_s"] || default_rate(),
       headers: [{"user-agent", "Ket-CRM-Sync/1"}]
     }}
  end

  @impl true
  def test(ctx) do
    case post(ctx, %{"test" => true, "adds" => [], "updates" => [], "removes" => []}) do
      {:ok, _failed} -> {:ok, %{}}
      {:error, m} -> {:error, m}
    end
  end

  @impl true
  def ensure_schema(_ctx, _sync), do: {:ok, nil}

  @impl true
  def upsert(ctx, sync, records) do
    {adds, updates} = Enum.split_with(records, &(&1.op == :add))
    row = fn r -> %{"match" => r.match, "user_id" => r.user_id, "props" => r.props} end

    send_batch(ctx, sync, records, %{
      "adds" => Enum.map(adds, row),
      "updates" => Enum.map(updates, row),
      "removes" => []
    })
    |> Map.new(fn {u, res} ->
      r = Enum.find(records, &(&1.user_id == u))
      {u, with({:ok, _, _} <- res, do: {:ok, r.match, r.op == :add})}
    end)
  end

  @impl true
  def membership(_ctx, _sync, :add, records), do: Destination.ok_all(records)
  def membership(ctx, sync, :remove, records), do: removes(ctx, sync, records, "unset")

  @impl true
  def remove(ctx, sync, records), do: removes(ctx, sync, records, "delete")

  defp removes(ctx, sync, records, action) do
    rows =
      for r <- records,
          do: %{
            "match" => r.remote_id || r.match,
            "user_id" => r.user_id,
            "action" => action,
            "dsr" => Map.get(r, :dsr, false)
          }

    send_batch(ctx, sync, records, %{"adds" => [], "updates" => [], "removes" => rows})
  end

  defp send_batch(ctx, sync, records, body) do
    body =
      Map.merge(body, %{
        "sync" => sync.id,
        "run" => ctx[:run_id],
        "destination" => ctx.id,
        "membership" => sync.membership,
        "on_exit" => to_string(sync.on_exit)
      })

    case post(ctx, body) do
      {:ok, failed} ->
        Map.new(records, &{&1.user_id, outcome(failed[&1.user_id], &1)})

      {:error, m} ->
        Destination.fail_all(records, m)
    end
  end

  defp outcome(nil, r), do: {:ok, r.remote_id, false}
  defp outcome(error, _r), do: {:error, error}

  defp post(ctx, body) do
    payload = Jason.encode!(body)
    id = "msg_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    ts = System.os_time(:second)

    headers = [
      {"webhook-id", id},
      {"webhook-timestamp", Integer.to_string(ts)},
      {"webhook-signature", Ket.Webhooks.sign(ctx.secret, id, ts, payload)}
    ]

    case HTTP.request(ctx, "POST", ctx.url, {:raw, payload}, headers) do
      {:ok, s, b} when s in 200..299 -> {:ok, failed(b)}
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end

  defp failed(%{"failed" => list}) when is_list(list) do
    for %{"user_id" => u} = f <- list, is_binary(u), into: %{} do
      {u, String.slice(to_string(f["error"] || "rejected by the receiver"), 0, 200)}
    end
  end

  defp failed(_b), do: %{}
end
