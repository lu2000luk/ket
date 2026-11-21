defmodule Ket.Webhooks.Verify do
  @moduledoc """
  Signature checks of incoming webhooks (03 §6.2, `Ket.Webhooks.Incoming`), over the raw body before anything is
  parsed or stored. Every comparison is constant-time (`Plug.Crypto.secure_compare/2`). After a rotation the
  previous secret is accepted too until `previous_expires_at`.

  | scheme | header | HMAC-SHA256 over | key | freshness / replay key |
  |---|---|---|---|---|
  | `standard_webhooks` | `webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64>` (space-separated list) | `<id>.<ts>.<body>` | base64-decoded part of `whsec_…` | ±5 min; the `webhook-id` |
  | `stripe` | `stripe-signature: t=<ts>,v1=<hex>[,v1=<hex>]` | `<ts>.<body>` | the `whsec_…` string | ±5 min; the signature |
  | `github` | `x-hub-signature-256: sha256=<hex>` | body | the secret string | none; `x-github-delivery` |
  | `hmac` | `signature_header` (default `x-signature`): `<hex>` or `sha256=<hex>` | body | the secret string | none; the signature |
  | `none` | — | — | — | — |

  The replay key is what `Ket.Webhooks.receive_incoming/3` dedupes deliveries on (`replay_period/1` seconds): within
  the window a replayed or redelivered request is acknowledged but runs once.
  """

  @tolerance_s 300
  @default_header "x-signature"

  @type reason :: :missing_signature | :stale_timestamp | :bad_signature

  @doc """
  Checks `body` under the endpoint's scheme; `headers` are lowercase names. `{:ok, replay_key | nil}`, or
  `{:error, reason}`.
  """
  @spec check(Ket.Webhooks.Incoming.t(), %{String.t() => String.t()}, binary(), integer()) ::
          {:ok, String.t() | nil} | {:error, reason()}
  def check(%{scheme: :none}, _headers, _body, _now), do: {:ok, nil}

  def check(%{scheme: :standard_webhooks} = e, h, body, now) do
    sigs = for "v1," <> s <- String.split(h["webhook-signature"] || "", " "), do: s

    with {:ok, id, ts} <- std_headers(h, sigs),
         :ok <- fresh(ts, now),
         :ok <- match(e, now, sigs, &Base.encode64(mac(std_key(&1), "#{id}.#{ts}.#{body}"))),
         do: {:ok, "id:" <> id}
  end

  def check(%{scheme: :stripe} = e, h, body, now) do
    parts =
      for part <- String.split(h["stripe-signature"] || "", ","),
          [k, v] <- [String.split(part, "=", parts: 2)],
          do: {String.trim(k), String.trim(v)}

    sigs = for {"v1", s} <- parts, do: String.downcase(s)

    with {:ok, ts} <- stripe_ts(parts, sigs),
         :ok <- fresh(ts, now),
         :ok <- match(e, now, sigs, &hex(mac(&1, "#{ts}.#{body}"))),
         do: {:ok, "sig:#{ts}:" <> hex(:crypto.hash(:sha256, body))}
  end

  def check(%{scheme: :github} = e, h, body, now) do
    with {:ok, sig} <- sha256_sig(h["x-hub-signature-256"]),
         :ok <- match(e, now, [sig], &hex(mac(&1, body))) do
      case h["x-github-delivery"] do
        nil -> {:ok, "sig:" <> sig}
        id -> {:ok, "id:" <> id}
      end
    end
  end

  def check(%{scheme: :hmac} = e, h, body, now) do
    with {:ok, sig} <- sha256_sig(h[e.signature_header || @default_header]),
         :ok <- match(e, now, [sig], &hex(mac(&1, body))),
         do: {:ok, "sig:" <> sig}
  end

  @doc "Seconds a replay key is remembered: twice the timestamp tolerance, or a day for schemes without one."
  @spec replay_period(atom()) :: pos_integer()
  def replay_period(scheme) when scheme in [:standard_webhooks, :stripe], do: 2 * @tolerance_s
  def replay_period(_scheme), do: 86_400

  @doc "The value scripts see as `ctx.webhook.verified` (03 §7): Standard Webhooks is an HMAC scheme."
  @spec label(atom()) :: String.t()
  def label(:standard_webhooks), do: "hmac"
  def label(scheme), do: Atom.to_string(scheme)

  defp std_headers(%{"webhook-id" => id, "webhook-timestamp" => ts}, [_ | _]) when id != "" do
    case Integer.parse(ts) do
      {ts, ""} -> {:ok, id, ts}
      _ -> {:error, :missing_signature}
    end
  end

  defp std_headers(_h, _sigs), do: {:error, :missing_signature}

  defp stripe_ts(parts, [_ | _]) do
    with {_, ts} <- List.keyfind(parts, "t", 0),
         {ts, ""} <- Integer.parse(ts) do
      {:ok, ts}
    else
      _ -> {:error, :missing_signature}
    end
  end

  defp stripe_ts(_parts, []), do: {:error, :missing_signature}

  defp sha256_sig("sha256=" <> hex), do: sha256_sig(hex)
  defp sha256_sig(hex) when is_binary(hex) and hex != "", do: {:ok, String.downcase(hex)}
  defp sha256_sig(_), do: {:error, :missing_signature}

  defp fresh(ts, now) when abs(now - ts) <= @tolerance_s, do: :ok
  defp fresh(_ts, _now), do: {:error, :stale_timestamp}

  # every live secret against every presented signature
  defp match(e, now, sigs, sign) do
    hit =
      Enum.any?(secrets(e, now), fn secret ->
        expected = sign.(secret)
        Enum.any?(sigs, &Plug.Crypto.secure_compare(&1, expected))
      end)

    if hit, do: :ok, else: {:error, :bad_signature}
  end

  defp secrets(%{secret: s, previous_secret: p, previous_expires_at: until}, now) do
    if p && until && DateTime.to_unix(until) > now, do: [s, p], else: [s]
  end

  defp std_key("whsec_" <> b64), do: Base.decode64!(b64)

  defp mac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
