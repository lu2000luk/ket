defmodule Ket.Webhooks.Verify do
  @moduledoc """
  Signature checks of incoming webhooks (03 §6.2, `Ket.Webhooks.Incoming`), over the raw body before anything is
  parsed or stored. Every comparison is constant-time (`Plug.Crypto.secure_compare/2`). After a rotation the
  previous secret is accepted too until `previous_expires_at`.

  | scheme | header | check | key | freshness / replay key |
  |---|---|---|---|---|
  | `standard_webhooks` | `webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64>` (space-separated list) | HMAC-SHA256 over `<id>.<ts>.<body>` | base64-decoded part of `whsec_…` | ±5 min; the `webhook-id` |
  | `stripe` | `stripe-signature: t=<ts>,v1=<hex>[,v1=<hex>]` | HMAC-SHA256 over `<ts>.<body>` | the `whsec_…` string | ±5 min; the signature |
  | `github` | `x-hub-signature-256: sha256=<hex>` | HMAC-SHA256 over the body | the secret | none; the signature |
  | `gitlab` | `x-gitlab-token: <secret>`; or GitLab's signing token as Standard Webhooks headers (`webhook-id`, `webhook-timestamp`, `webhook-signature`) when present | equality; or HMAC-SHA256 over `<id>.<ts>.<body>` | the secret (`whsec_` base64-decoded) | none, or ±5 min when signed; `idempotency-key` / `x-gitlab-event-uuid` (unsigned: the token is a static secret), or the `webhook-id` |
  | `gitea` | `x-gitea-signature: <hex>` (Forgejo `x-forgejo-signature`) | HMAC-SHA256 over the body | the secret | none; the signature |
  | `slack` | `x-slack-signature: v0=<hex>`, `x-slack-request-timestamp` | HMAC-SHA256 over `v0:<ts>:<body>` | the app's signing secret | ±5 min; the signature |
  | `shopify` | `x-shopify-hmac-sha256: <base64>` | HMAC-SHA256 over the body | the app's client secret | none; the signature |
  | `twilio` | `x-twilio-signature: <base64>` | HMAC-SHA1 over the URL Twilio called, then each form parameter `name ‖ value` sorted by name | the auth token | none; the signature |
  | `jwt` | `authorization: Bearer <jwt>` | HS256 (HS384, HS512) JWS; `exp` / `nbf` when present (±60 s) | the secret | `exp`; the `jti`, else the signature, plus the body hash (a token is often reused) |
  | `basic` | `authorization: Basic <base64 user:password>` | equality | `user:password` | none; none |
  | `hmac` | `signature_header` (default `x-signature`): `<hex>` or `sha256=<hex>` | HMAC-SHA256 over the body | the secret | none; none (no nonce: equal bodies are distinct requests) |
  | `bearer` | `authorization: Bearer <secret>` | equality | the secret | none; none (Alertmanager `http_config` credentials) |
  | `grafana` | `signature_header` (default `x-grafana-alerting-signature`): `<hex>`; optional `timestamp_header` | HMAC-SHA256 over the body, or `<ts>:<body>` when the endpoint names a timestamp header | the secret | ±5 min with a timestamp; the signature |
  | `cap` | `cap-signature: t=<ts>,v1=<hex>` (capd) | HMAC-SHA256 over `<ts>.<body>` (Stripe's construction) | the secret | ±5 min; the signature |
  | `typeform` | `typeform-signature: sha256=<base64>` | HMAC-SHA256 over the body | the secret Ket registered the webhook with | none; the signature |
  | `tally` | `tally-signature: <base64>` | HMAC-SHA256 over the body, else over its re-serialization (Tally signs `JSON.stringify` of the parsed body) | the webhook's signing secret | none; the signature |
  | `surveymonkey` | `sm-signature: <base64>` | HMAC-SHA1 over the body | `<client_id>&<client_secret>` of the app | none; the signature |
  | `url_secret` | the `key` query parameter of the URL called | equality | the secret | none; none (Jotform, Fillout and Pub/Sub pushes are unsigned: their payloads are re-fetched or only trigger a poll) |
  | `docusign` | `x-docusign-signature-1` (`-2`, ... one per HMAC key of the account) | base64 HMAC-SHA256 over the body, any of them | a Connect HMAC key | none; the body's hash |
  | `dropbox_sign` | none: `event.event_hash` in the JSON of the form field `json` | hex HMAC-SHA256 over `event_time ‖ event_type` | the API key | none; the hash and the JSON's (the signature does not cover the rest of the payload, so Ket reads the state from the API) |
  | `documenso` | `x-documenso-secret: <secret>` | equality | the secret | none; none |
  | `opensign` | `x-webhook-signature: <hex>` | HMAC-SHA256 over the body, else over its re-serialization (OpenSign signs `JSON.stringify` of the payload) | the webhook security key | none; the signature |
  | `none` | — | — | — | — |

  Twilio signs the public URL it was configured with: `check/5` takes it as `opts[:url]` (the edge passes
  `KET_PUBLIC_URL` + path + query, else the request URL). Form parameters are read from an
  `application/x-www-form-urlencoded` body; other bodies sign the URL alone.

  The replay key is what `Ket.Webhooks.receive_incoming/4` dedupes deliveries on (`replay_period/1` seconds): within
  the window a replayed or redelivered request is acknowledged but runs once. A key is always a signed value: the
  unsigned delivery-id headers of GitHub, Gitea and Shopify are not used, since a captured request could be replayed
  with a new id each time (a provider's own redelivery has the same body, so the same signature).
  """

  @tolerance_s 300
  @jwt_leeway_s 60
  @default_header "x-signature"
  @jwt_algs %{"HS256" => :sha256, "HS384" => :sha384, "HS512" => :sha512}

  @type reason :: :missing_signature | :stale_timestamp | :bad_signature

  @doc """
  Checks `body` under the endpoint's scheme; `headers` are lowercase names. `{:ok, replay_key | nil}`, or
  `{:error, reason}`. `opts[:url]`: the URL the sender signed (Twilio).
  """
  @spec check(
          Ket.Webhooks.Incoming.t(),
          %{String.t() => String.t()},
          binary(),
          integer(),
          keyword()
        ) ::
          {:ok, String.t() | nil} | {:error, reason()}
  def check(e, headers, body, now, opts \\ [])

  def check(%{scheme: :none}, _headers, _body, _now, _opts), do: {:ok, nil}

  def check(%{scheme: :standard_webhooks} = e, h, body, now, _opts) do
    sigs = for "v1," <> s <- String.split(h["webhook-signature"] || "", " "), do: s

    with {:ok, id, ts} <- std_headers(h, sigs),
         :ok <- fresh(ts, now),
         :ok <- match(e, now, sigs, &Base.encode64(mac(std_key(&1), "#{id}.#{ts}.#{body}"))),
         do: {:ok, "id:" <> id}
  end

  def check(%{scheme: :stripe} = e, h, body, now, _opts),
    do: timestamped(e, h["stripe-signature"], body, now)

  def check(%{scheme: :cap} = e, h, body, now, _opts),
    do: timestamped(e, h["cap-signature"], body, now)

  def check(%{scheme: :bearer} = e, h, _body, now, _opts) do
    with {:ok, "Bearer " <> token} <- present(h["authorization"]),
         :ok <- match(e, now, [String.trim(token)], & &1) do
      {:ok, nil}
    else
      {:error, :bad_signature} -> {:error, :bad_signature}
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :grafana} = e, h, body, now, _opts) do
    header = Map.get(e, :signature_header) || "x-grafana-alerting-signature"

    with {:ok, sig} <- sha256_sig(h[header]),
         {:ok, data} <- grafana_data(Map.get(e, :timestamp_header), h, body, now),
         :ok <- match(e, now, [sig], &hex(mac(&1, data))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :github} = e, h, body, now, _opts) do
    with {:ok, sig} <- sha256_sig(h["x-hub-signature-256"]),
         :ok <- match(e, now, [sig], &hex(mac(&1, body))),
         do: {:ok, "sig:" <> sig}
  end

  # GitLab 19.1 signing tokens send Standard Webhooks headers (14 §4.3); without them the plain `x-gitlab-token`
  def check(%{scheme: :gitlab} = e, %{"webhook-signature" => _} = h, body, now, _opts) do
    sigs = for "v1," <> s <- String.split(h["webhook-signature"], " "), do: s

    with {:ok, id, ts} <- std_headers(h, sigs),
         :ok <- fresh(ts, now),
         :ok <- match(e, now, sigs, &Base.encode64(mac(signing_key(&1), "#{id}.#{ts}.#{body}"))),
         do: {:ok, "id:" <> id}
  end

  def check(%{scheme: :gitlab} = e, h, _body, now, _opts) do
    with {:ok, token} <- present(h["x-gitlab-token"]),
         :ok <- match(e, now, [token], & &1) do
      # `idempotency-key` is the one GitLab keeps across retries of a delivery
      key = h["idempotency-key"] || h["x-gitlab-event-uuid"]
      {:ok, key && "id:" <> key}
    end
  end

  def check(%{scheme: :gitea} = e, h, body, now, _opts) do
    with {:ok, sig} <- sha256_sig(h["x-gitea-signature"] || h["x-forgejo-signature"]),
         :ok <- match(e, now, [sig], &hex(mac(&1, body))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :slack} = e, h, body, now, _opts) do
    with {:ok, "v0=" <> sig} <- present(h["x-slack-signature"]),
         {ts, ""} <- Integer.parse(h["x-slack-request-timestamp"] || ""),
         :ok <- fresh(ts, now),
         sig = String.downcase(sig),
         :ok <- match(e, now, [sig], &hex(mac(&1, "v0:#{ts}:#{body}"))) do
      {:ok, "sig:" <> sig}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :shopify} = e, h, body, now, _opts) do
    with {:ok, sig} <- present(h["x-shopify-hmac-sha256"]),
         :ok <- match(e, now, [sig], &Base.encode64(mac(&1, body))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :twilio} = e, h, body, now, opts) do
    with {:ok, sig} <- present(h["x-twilio-signature"]),
         {:ok, url} <- present(opts[:url]) do
      data = url <> twilio_params(h["content-type"], body)

      with :ok <- match(e, now, [sig], &Base.encode64(:crypto.mac(:hmac, :sha, &1, data))),
           do: {:ok, "sig:" <> sig}
    end
  end

  def check(%{scheme: :jwt} = e, h, body, now, _opts) do
    with {:ok, "Bearer " <> jwt} <- present(h["authorization"]),
         [head, payload, sig] <- String.split(jwt, "."),
         {:ok, %{"alg" => alg}} <- b64json(head),
         {:ok, digest} <- Map.fetch(@jwt_algs, alg),
         {:ok, claims} when is_map(claims) <- b64json(payload),
         {:ok, raw} <- Base.url_decode64(sig, padding: false),
         :ok <-
           match(e, now, [raw], &:crypto.mac(:hmac, digest, &1, head <> "." <> payload)),
         :ok <- jwt_time(claims, now) do
      # the JWS does not cover the body and senders reuse one token (Pub/Sub caches it for an hour): bind the body
      id = if is_binary(claims["jti"]), do: "id:" <> claims["jti"], else: "sig:" <> sig
      {:ok, id <> ":" <> hex(:crypto.hash(:sha256, body))}
    else
      {:error, reason} when reason in [:bad_signature, :stale_timestamp] -> {:error, reason}
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :basic} = e, h, _body, now, _opts) do
    with {:ok, "Basic " <> b64} <- present(h["authorization"]),
         {:ok, pair} <- Base.decode64(String.trim(b64)),
         :ok <- match(e, now, [pair], & &1) do
      {:ok, nil}
    else
      {:error, :bad_signature} -> {:error, :bad_signature}
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :typeform} = e, h, body, now, _opts) do
    with {:ok, "sha256=" <> sig} <- present(h["typeform-signature"]),
         :ok <- match(e, now, [sig], &Base.encode64(mac(&1, body))) do
      {:ok, "sig:" <> sig}
    else
      {:error, :bad_signature} -> {:error, :bad_signature}
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :tally} = e, h, body, now, _opts) do
    with {:ok, sig} <- present(h["tally-signature"]),
         :ok <-
           first_match(e, now, sig, [body, reserialized(body)], &Base.encode64(mac(&1, &2))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :surveymonkey} = e, h, body, now, _opts) do
    with {:ok, sig} <- present(h["sm-signature"]),
         :ok <- match(e, now, [sig], &Base.encode64(:crypto.mac(:hmac, :sha, &1, body))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :url_secret} = e, _h, _body, now, opts) do
    with {:ok, url} <- present(opts[:url]),
         {:ok, key} <- present(url_key(url)),
         :ok <- match(e, now, [key], & &1),
         do: {:ok, nil}
  end

  def check(%{scheme: :docusign} = e, h, body, now, _opts) do
    sigs = for {"x-docusign-signature-" <> _, s} <- h, s != "", do: s

    with [_ | _] <- sigs,
         :ok <- match(e, now, sigs, &Base.encode64(mac(&1, body))) do
      {:ok, "sig:" <> hex(:crypto.hash(:sha256, body))}
    else
      [] -> {:error, :missing_signature}
      error -> error
    end
  end

  def check(%{scheme: :dropbox_sign} = e, h, body, now, _opts) do
    with json when is_binary(json) <- form_field(h["content-type"], body, "json"),
         {:ok, %{"event" => %{"event_hash" => sig, "event_time" => at, "event_type" => type}}}
         when is_binary(sig) and is_binary(type) and (is_binary(at) or is_integer(at)) <-
           Jason.decode(json),
         :ok <- match(e, now, [String.downcase(sig)], &hex(mac(&1, "#{at}#{type}"))) do
      {:ok, "sig:#{sig}:" <> hex(:crypto.hash(:sha256, json))}
    else
      {:error, :bad_signature} -> {:error, :bad_signature}
      _ -> {:error, :missing_signature}
    end
  end

  def check(%{scheme: :documenso} = e, h, _body, now, _opts) do
    with {:ok, secret} <- present(h["x-documenso-secret"]),
         :ok <- match(e, now, [secret], & &1),
         do: {:ok, nil}
  end

  def check(%{scheme: :opensign} = e, h, body, now, _opts) do
    with {:ok, sig} <- sha256_sig(h["x-webhook-signature"]),
         :ok <- first_match(e, now, sig, [body, reserialized(body)], &hex(mac(&1, &2))),
         do: {:ok, "sig:" <> sig}
  end

  def check(%{scheme: :hmac} = e, h, body, now, _opts) do
    with {:ok, sig} <- sha256_sig(h[e.signature_header || @default_header]),
         :ok <- match(e, now, [sig], &hex(mac(&1, body))),
         do: {:ok, nil}
  end

  @doc """
  The text of field `name` of a form body (`multipart/form-data` or urlencoded), nil without one. For a vendor that
  sends its JSON in a form (Dropbox Sign).
  """
  @spec form_field(String.t() | nil, binary(), String.t()) :: String.t() | nil
  def form_field("multipart/form-data" <> _ = type, body, name) do
    with [_, boundary] <- Regex.run(~r/boundary="?([^";,\s]{1,200})"?/i, type) do
      body
      |> :binary.split("--" <> boundary, [:global])
      |> Enum.find_value(&part(&1, name))
    end
  end

  def form_field("application/x-www-form-urlencoded" <> _, body, name) do
    body |> URI.decode_query() |> Map.get(name)
  rescue
    ArgumentError -> nil
  end

  def form_field(_type, _body, _name), do: nil

  defp part(part, name) do
    with [head, text] <- :binary.split(part, "\r\n\r\n"),
         true <- head =~ ~r/;\s*name="?#{Regex.escape(name)}"?\s*(;|\r|\n|\z)/i do
      String.replace_suffix(text, "\r\n", "")
    else
      _ -> nil
    end
  end

  @doc "Seconds a replay key is remembered: twice the timestamp tolerance, or a day for schemes without one."
  @spec replay_period(atom()) :: pos_integer()
  def replay_period(scheme) when scheme in [:standard_webhooks, :stripe, :slack, :cap],
    do: 2 * @tolerance_s

  def replay_period(_scheme), do: 86_400

  @doc """
  The value scripts see as `ctx.webhook.verified` (03 §7 `IncomingWebhookContext`): the scheme name, e.g.
  `"standard_webhooks"`, `"stripe"`, `"none"`.
  """
  @spec label(atom()) :: String.t()
  def label(scheme), do: Atom.to_string(scheme)

  # --- source addresses ----------------------------------------------------------------------------------------

  @doc "Whether `cidr` is an IPv4/IPv6 address or `address/bits`."
  @spec cidr?(term()) :: boolean()
  def cidr?(cidr), do: match?({:ok, _, _}, parse_cidr(cidr))

  @doc "Whether the client address `ip` (a string) is inside one of `cidrs`; an empty or nil list allows every address."
  @spec source_allowed?([String.t()] | nil, String.t()) :: boolean()
  def source_allowed?(cidrs, _ip) when cidrs in [nil, []], do: true

  def source_allowed?(cidrs, ip) do
    case :inet.parse_address(to_charlist(ip)) do
      {:ok, addr} ->
        bin = bits(addr)
        Enum.any?(cidrs, &in_cidr?(bin, parse_cidr(&1)))

      _ ->
        false
    end
  end

  defp in_cidr?(bin, {:ok, net, n}) when bit_size(net) == bit_size(bin) do
    <<a::bitstring-size(^n), _::bitstring>> = bin
    <<b::bitstring-size(^n), _::bitstring>> = net
    a == b
  end

  defp in_cidr?(_bin, _net), do: false

  defp parse_cidr(c) when is_binary(c) do
    {addr, len} =
      case String.split(c, "/", parts: 2) do
        [a, l] -> {a, Integer.parse(l)}
        [a] -> {a, nil}
      end

    with {:ok, ip} <- :inet.parse_address(to_charlist(addr)),
         net = bits(ip),
         max = bit_size(net),
         n when is_integer(n) and n >= 0 and n <= max <- bits_len(len, max) do
      {:ok, net, n}
    else
      _ -> :error
    end
  end

  defp parse_cidr(_), do: :error

  defp bits_len(nil, max), do: max
  defp bits_len({n, ""}, _max), do: n
  defp bits_len(_, _), do: :error

  defp bits({a, b, c, d}), do: <<a, b, c, d>>

  defp bits(v6) when tuple_size(v6) == 8,
    do: for(x <- Tuple.to_list(v6), into: <<>>, do: <<x::16>>)

  # --- helpers -------------------------------------------------------------------------------------------------

  defp std_headers(%{"webhook-id" => id, "webhook-timestamp" => ts}, [_ | _]) when id != "" do
    case Integer.parse(ts) do
      {ts, ""} -> {:ok, id, ts}
      _ -> {:error, :missing_signature}
    end
  end

  defp std_headers(_h, _sigs), do: {:error, :missing_signature}

  # Stripe's `t=<ts>,v1=<hex>[,v1=<hex>]` over `<ts>.<body>` (also capd's `cap-signature`)
  defp timestamped(e, header, body, now) do
    parts =
      for part <- String.split(header || "", ","),
          [k, v] <- [String.split(part, "=", parts: 2)],
          do: {String.trim(k), String.trim(v)}

    sigs = for {"v1", s} <- parts, do: String.downcase(s)

    with {:ok, ts} <- stripe_ts(parts, sigs),
         :ok <- fresh(ts, now),
         :ok <- match(e, now, sigs, &hex(mac(&1, "#{ts}.#{body}"))),
         do: {:ok, "sig:#{ts}:" <> hex(:crypto.hash(:sha256, body))}
  end

  # Grafana signs `<ts>:<body>` when its contact point sets a timestamp header; an endpoint that names one requires it
  defp grafana_data(nil, _h, body, _now), do: {:ok, body}

  defp grafana_data(header, h, body, now) do
    with {:ok, raw} <- present(h[header]),
         {ts, ""} <- Integer.parse(raw),
         :ok <- fresh(ts, now) do
      {:ok, "#{raw}:#{body}"}
    else
      {:error, _} = error -> error
      _ -> {:error, :missing_signature}
    end
  end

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

  defp present(v) when is_binary(v) and v != "", do: {:ok, v}
  defp present(_), do: {:error, :missing_signature}

  defp fresh(ts, now) when abs(now - ts) <= @tolerance_s, do: :ok
  defp fresh(_ts, _now), do: {:error, :stale_timestamp}

  defp jwt_time(claims, now) do
    exp = claims["exp"]
    nbf = claims["nbf"]

    cond do
      exp != nil and not (is_number(exp) and exp + @jwt_leeway_s >= now) ->
        {:error, :stale_timestamp}

      nbf != nil and not (is_number(nbf) and nbf - @jwt_leeway_s <= now) ->
        {:error, :stale_timestamp}

      true ->
        :ok
    end
  end

  defp b64json(part) do
    with {:ok, raw} <- Base.url_decode64(part, padding: false), do: Jason.decode(raw)
  end

  # Twilio: the form parameters sorted by name, each name directly followed by its value
  defp twilio_params("application/x-www-form-urlencoded" <> _, body) do
    body
    |> URI.query_decoder()
    |> Enum.sort()
    |> Enum.map_join(fn {k, v} -> k <> v end)
  rescue
    # malformed percent-encoding in an unauthenticated body: it cannot match any signature
    ArgumentError -> <<0>>
  end

  defp twilio_params(_type, _body), do: ""

  # Tally computes its signature over `JSON.stringify(body)`: the parsed body re-encoded with its key order kept
  defp reserialized(body) do
    case Jason.decode(body, objects: :ordered_objects) do
      {:ok, v} -> Jason.encode!(v)
      _ -> nil
    end
  end

  defp first_match(e, now, sig, datas, sign) do
    if Enum.any?(
         datas,
         &(is_binary(&1) and match(e, now, [sig], fn s -> sign.(s, &1) end) == :ok)
       ),
       do: :ok,
       else: {:error, :bad_signature}
  end

  defp url_key(url) do
    case URI.parse(url).query do
      nil -> nil
      q -> q |> URI.decode_query() |> Map.get("key")
    end
  rescue
    ArgumentError -> nil
  end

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

  # a GitLab signing token pasted as the endpoint secret may be `whsec_<base64>` or a plain string
  defp signing_key("whsec_" <> b64 = s) do
    case Base.decode64(b64) do
      {:ok, key} -> key
      :error -> s
    end
  end

  defp signing_key(s), do: s

  defp mac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
