defmodule Ket.Messaging.Callbacks do
  @moduledoc """
  Provider callbacks (05 §11.4): `POST /api/v1/messaging/callbacks/<provider>/<chn_id>`. Each is verified with the
  connection's own credentials before anything is read:

    * `ses`: an SNS message (SES event publishing or identity notifications): RSA signature (`SignatureVersion` 1
      SHA1 or 2 SHA256) over the SNS string-to-sign, certificate from `https://sns.<region>.amazonaws.com/….pem`
      (fetched once per URL); the config's `topic_arn` is required and must match; a `SubscriptionConfirmation` is
      confirmed by fetching its `SubscribeURL` (an SNS host too);
    * `postmark`: HTTP basic auth with `webhook_user` / `webhook_password`;
    * `resend`: Svix signature (`svix-id`, `svix-timestamp`, `svix-signature`, the `whsec_` `webhook_secret`;
      Standard Webhooks, 5 min tolerance);
    * `sendgrid`: ECDSA P-256 signature (`X-Twilio-Email-Event-Webhook-Signature`) over timestamp + body with the
      `webhook_public_key`;
    * `mailgun`: HMAC-SHA256 of timestamp + token with the `webhook_signing_key`, at most 15 minutes old.

  A connection without its verification secret refuses every callback. Each event finds its delivery by the
  provider message id and moves it (`delivered`, `opened`, `clicked`, `bounced` with reason `hard`/`soft`,
  `complained`, `unsubscribed`; a repeat of the current status is ignored), and hard bounces, complaints and
  provider unsubscribes add the address to the env's suppressions (`hard_bounce`, `complaint`, `unsubscribe_all`).
  The analytics rows go through the `Ket.Messaging.Log` batcher.

  Broadcast stats (22 §6, #420): an open carries the provider's user agent, address, time and machine flag, and its
  analytics row says whether it was a machine open (`Ket.Messaging.MachineOpen`); a repeat open or click of a
  delivery is not applied again but still logged, for the total counts.
  """
  alias Ket.Error
  alias Ket.Ingest.RateLimit
  alias Ket.Messaging.{Connections, Deliveries, Email, MachineOpen, ScriptProviders, Suppressions}
  alias Ket.Webhooks.{Incoming, Verify}

  @mailgun_tolerance_s 900
  # script callbacks cost a sandbox run before any signature check: a bucket per connection (429 past it)
  @script_rate {50, 200}
  @sns_host ~r/\Asns\.[a-z0-9-]+\.amazonaws\.com(\.cn)?\z/

  @doc """
  Verifies and applies one callback request: `headers` (lowercase names), raw `body`. `{:ok, %{events, applied}}`,
  `unauthenticated` (bad or missing signature), `invalid_input` (malformed) or `not_found` (no such connection of
  that provider).

  Provider `script` (05 §11.4.1): a `script:<slug>` connection's `messaging.provider.callback:<slug>` hook verifies
  the request itself (it also gets `method` and `query`) and returns the events; they are applied as above, and
  its optional `response` (`%{"status", "body"}`) is returned as `response` for the HTTP answer. No callback
  handler: `not_found`; over 50 requests/s (burst 200) per connection: `rate_limited`; a failed or timed-out hook: `script_error` (500, so the provider retries).
  """
  @spec handle(String.t(), String.t(), %{headers: map(), body: binary()}) ::
          {:ok, map()} | {:error, Error.t()}
  def handle("script", id, req) do
    with {:ok, c} <- Connections.fetch(id),
         true <-
           ScriptProviders.script?(c.provider) ||
             {:error, Error.new(:not_found, "channel connection not found")},
         :ok <- script_rate(c.id),
         # the hook gets the body as text
         true <-
           String.valid?(req.body) ||
             {:error, Error.new(:invalid_input, "the callback body is not UTF-8 text")},
         {:ok, r} <- ScriptProviders.callback(c, req) do
      events = Enum.map(r["events"], &script_event/1)
      applied = Enum.count(events, &apply_event(c, &1))
      {:ok, %{events: length(events), applied: applied, response: r["response"]}}
    end
  end

  def handle(provider, id, %{headers: h, body: body}) do
    with {:ok, c} <- Connections.fetch(id),
         true <-
           c.provider == provider ||
             {:error, Error.new(:not_found, "channel connection not found")},
         {:ok, secrets} <- Connections.secrets(c),
         {:ok, events} <- verify(provider, c, secrets, h, body) do
      applied = Enum.count(events, &apply_event(c, &1))
      {:ok, %{events: length(events), applied: applied}}
    end
  end

  @doc false
  def script_rate_key(id), do: {:messaging_callback, id}

  defp script_rate(id) do
    case RateLimit.check_bucket(script_rate_key(id), 1, @script_rate) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error,
         Error.new(:rate_limited, "too many callbacks: retry in #{secs} s", %{retry_after: secs})}
    end
  end

  # a bounce without its kind counts as soft (no suppression)
  defp script_event(e) do
    bounce = e["bounce"] || if(e["status"] == "bounced", do: "soft")
    ev(e["providerMessageId"], e["status"], nil, bounce)
  end

  # --- verification and parsing ------------------------------------------------------------------------------------

  defp verify("postmark", _c, s, h, body) do
    with {:ok, pair} <- need(s["webhook_user"] && "#{s["webhook_user"]}:#{s["webhook_password"]}"),
         :ok <- check(%Incoming{scheme: :basic, secret: pair}, h, body),
         {:ok, json} <- json(body) do
      {:ok, json |> List.wrap() |> Enum.flat_map(&postmark/1)}
    end
  end

  defp verify("resend", _c, s, h, body) do
    svix = %{
      "webhook-id" => h["svix-id"] || h["webhook-id"],
      "webhook-timestamp" => h["svix-timestamp"] || h["webhook-timestamp"],
      "webhook-signature" => h["svix-signature"] || h["webhook-signature"]
    }

    with {:ok, secret} <- need(s["webhook_secret"]),
         :ok <- check(%Incoming{scheme: :standard_webhooks, secret: secret}, svix, body),
         {:ok, json} <- json(body) do
      {:ok, resend(json)}
    end
  end

  defp verify("sendgrid", _c, s, h, body) do
    with {:ok, key} <- need(s["webhook_public_key"]),
         true <- sendgrid_signed?(key, h, body) || unauthenticated(),
         {:ok, json} <- json(body) do
      {:ok, json |> List.wrap() |> Enum.flat_map(&sendgrid/1)}
    end
  end

  defp verify("mailgun", _c, s, _h, body) do
    with {:ok, key} <- need(s["webhook_signing_key"]),
         {:ok, %{"signature" => sig} = json} <- json(body),
         true <- mailgun_signed?(key, sig) || unauthenticated() do
      {:ok, mailgun(json["event-data"] || %{})}
    end
  end

  defp verify("ses", c, _s, _h, body) do
    # any AWS account can sign SNS messages for its own topic: the configured topic is the credential
    with {:ok, _} <- need(c.config["topic_arn"]),
         {:ok, %{"Type" => type} = m} <- json(body),
         :ok <- sns_signed(m),
         :ok <- topic(c, m) do
      sns_message(type, m)
    else
      {:ok, _} -> {:error, Error.new(:invalid_input, "not an SNS message")}
      e -> e
    end
  end

  defp verify(_provider, _c, _s, _h, _body),
    do: {:error, Error.new(:not_found, "this provider has no callbacks")}

  defp sns_message("Notification", m) do
    with {:ok, msg} <- json(m["Message"] || ""), do: {:ok, ses(msg)}
  end

  defp sns_message("SubscriptionConfirmation", m) do
    with :ok <- sns_confirm(m["SubscribeURL"]), do: {:ok, []}
  end

  defp sns_message(_type, _m), do: {:ok, []}

  defp need(v) when is_binary(v) and v != "", do: {:ok, v}

  defp need(_),
    do: {:error, Error.new(:unauthenticated, "the connection has no callback credentials")}

  defp check(incoming, h, body) do
    case Verify.check(incoming, h, body, System.os_time(:second)) do
      {:ok, _} -> :ok
      {:error, _} -> unauthenticated()
    end
  end

  defp unauthenticated,
    do: {:error, Error.new(:unauthenticated, "callback signature does not verify")}

  defp json(body) do
    case Jason.decode(body) do
      {:ok, v} when is_map(v) or is_list(v) -> {:ok, v}
      _ -> {:error, Error.new(:invalid_input, "body is not a JSON object")}
    end
  end

  # SendGrid: base64 DER ECDSA signature over `timestamp <> body`; the key is base64 SPKI (PEM armor optional)
  defp sendgrid_signed?(key, h, body) do
    with sig when is_binary(sig) <- h["x-twilio-email-event-webhook-signature"],
         ts when is_binary(ts) <- h["x-twilio-email-event-webhook-timestamp"],
         {:ok, der} <- Base.decode64(String.trim(sig)),
         [entry] <- :public_key.pem_decode(pem(key, "PUBLIC KEY")) do
      :public_key.verify(ts <> body, :sha256, der, :public_key.pem_entry_decode(entry))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp pem(key, label) do
    if String.contains?(key, "-----BEGIN"),
      do: key,
      else: "-----BEGIN #{label}-----\n#{String.trim(key)}\n-----END #{label}-----\n"
  end

  defp mailgun_signed?(key, %{"timestamp" => ts, "token" => token, "signature" => sig})
       when is_binary(token) and is_binary(sig) do
    ts = to_string(ts)

    with {t, ""} <- Integer.parse(ts),
         true <- abs(System.os_time(:second) - t) <= @mailgun_tolerance_s do
      mac = :crypto.mac(:hmac, :sha256, key, ts <> token) |> Base.encode16(case: :lower)
      byte_size(mac) == byte_size(sig) and :crypto.hash_equals(mac, sig)
    else
      _ -> false
    end
  end

  defp mailgun_signed?(_key, _sig), do: false

  # --- SNS ---------------------------------------------------------------------------------------------------------

  defp sns_signed(m) do
    digest =
      case m["SignatureVersion"] do
        "1" -> :sha
        "2" -> :sha256
        _ -> nil
      end

    with true <- digest != nil,
         {:ok, sig} <- Base.decode64(m["Signature"] || ""),
         {:ok, key} <- sns_key(m["SigningCertURL"]),
         true <- :public_key.verify(sns_string(m), digest, sig, key) do
      :ok
    else
      _ -> unauthenticated()
    end
  rescue
    _ -> unauthenticated()
  end

  defp sns_string(%{"Type" => "Notification"} = m),
    do: sns_fields(m, ~w(Message MessageId Subject Timestamp TopicArn Type))

  defp sns_string(m),
    do: sns_fields(m, ~w(Message MessageId SubscribeURL Timestamp Token TopicArn Type))

  defp sns_fields(m, keys), do: for(k <- keys, v = m[k], v != nil, into: "", do: "#{k}\n#{v}\n")

  defp sns_url?(url) do
    case URI.new(url || "") do
      {:ok, %URI{scheme: "https", host: host}} when is_binary(host) ->
        Regex.match?(@sns_host, host)

      _ ->
        false
    end
  end

  defp sns_key(url) do
    with true <- sns_url?(url) and String.ends_with?(URI.parse(url).path || "", ".pem"),
         {:ok, pem} <- sns_cert(url),
         [{:Certificate, der, _} | _] <- :public_key.pem_decode(pem) do
      tbs = der |> :public_key.pkix_decode_cert(:otp) |> elem(1)
      # OTPTBSCertificate.subjectPublicKeyInfo → OTPSubjectPublicKeyInfo.subjectPublicKey
      {:ok, tbs |> elem(7) |> elem(2)}
    else
      _ -> :error
    end
  end

  defp sns_cert(url) do
    case :persistent_term.get({__MODULE__, :sns_cert, url}, nil) do
      nil ->
        case Ket.Egress.request("GET", url, [], "", Ket.Messaging.egress_opts()) do
          {:ok, %{status: 200, body: pem}} ->
            put_sns_cert(url, pem)
            {:ok, pem}

          _ ->
            :error
        end

      pem ->
        {:ok, pem}
    end
  end

  @doc false
  # caches an SNS signing certificate (tests place one for a fake cert URL)
  def put_sns_cert(url, pem), do: :persistent_term.put({__MODULE__, :sns_cert, url}, pem)

  defp sns_confirm(url) do
    with true <- sns_url?(url),
         {:ok, %{status: s}} when s in 200..299 <-
           Ket.Egress.request("GET", url, [], "", Ket.Messaging.egress_opts()) do
      :ok
    else
      _ -> {:error, Error.new(:unavailable, "the SNS subscription could not be confirmed")}
    end
  end

  defp topic(%{config: %{"topic_arn" => arn}}, m) do
    if m["TopicArn"] == arn,
      do: :ok,
      else: {:error, Error.new(:forbidden, "unexpected SNS topic")}
  end

  # --- provider events → `%{id, status, bounce, email}` -------------------------------------------------------------

  # event names that map to a status with no further detail, per provider
  @ses_status %{"Delivery" => "delivered", "Open" => "opened", "Click" => "clicked"}
  @postmark_status %{
    "Delivery" => "delivered",
    "SpamComplaint" => "complained",
    "Open" => "opened",
    "Click" => "clicked"
  }
  @resend_status %{
    "email.delivered" => "delivered",
    "email.complained" => "complained",
    "email.opened" => "opened",
    "email.clicked" => "clicked"
  }
  @sendgrid_status %{
    "delivered" => "delivered",
    "spamreport" => "complained",
    "open" => "opened",
    "click" => "clicked",
    "unsubscribe" => "unsubscribed",
    "group_unsubscribe" => "unsubscribed"
  }
  @mailgun_status %{
    "delivered" => "delivered",
    "complained" => "complained",
    "opened" => "opened",
    "clicked" => "clicked",
    "unsubscribed" => "unsubscribed"
  }

  defp plain(statuses, type, id, to) do
    case statuses do
      %{^type => status} -> [ev(id, status, to)]
      _ -> []
    end
  end

  defp ses(msg) do
    mail = msg["mail"] || %{}

    ses_event(
      msg["eventType"] || msg["notificationType"],
      msg,
      mail["messageId"],
      List.first(mail["destination"] || [])
    )
  end

  defp ses_event("Bounce", msg, id, to) do
    b = msg["bounce"] || %{}
    kind = if b["bounceType"] == "Permanent", do: "hard", else: "soft"
    for r <- recipients(b["bouncedRecipients"], to), do: ev(id, "bounced", r, kind)
  end

  defp ses_event("Complaint", msg, id, to) do
    for r <- recipients((msg["complaint"] || %{})["complainedRecipients"], to),
        do: ev(id, "complained", r)
  end

  defp ses_event("Open", msg, id, to) do
    o = msg["open"] || %{}

    @ses_status
    |> plain("Open", id, to)
    |> opened(%{user_agent: o["userAgent"], ip: o["ipAddress"], opened_at: o["timestamp"]})
  end

  defp ses_event(type, _msg, id, to), do: plain(@ses_status, type, id, to)

  defp recipients(list, _fallback) when is_list(list) and list != [],
    do: for(%{"emailAddress" => a} <- list, do: a)

  defp recipients(_list, fallback), do: [fallback]

  defp postmark(%{"RecordType" => type, "MessageID" => id} = e),
    do: postmark_event(type, e, id, e["Email"] || e["Recipient"])

  defp postmark(_), do: []

  defp postmark_event("Bounce", e, id, to) do
    kind = if e["Type"] in ~w(HardBounce BadEmailAddress), do: "hard", else: "soft"
    [ev(id, "bounced", to, kind)]
  end

  defp postmark_event("SubscriptionChange", %{"SuppressSending" => true}, id, to),
    do: [ev(id, "unsubscribed", to)]

  defp postmark_event("Open", e, id, to) do
    @postmark_status
    |> plain("Open", id, to)
    |> opened(%{
      flag: MachineOpen.flag(e["MachineOpen"]),
      user_agent: e["UserAgent"],
      ip: get_in(e, ["Geo", "IP"]),
      opened_at: e["ReceivedAt"]
    })
  end

  defp postmark_event(type, _e, id, to), do: plain(@postmark_status, type, id, to)

  defp resend(%{"type" => "email.bounced", "data" => %{"email_id" => id} = d}),
    do: [ev(id, "bounced", resend_to(d), resend_bounce(d["bounce"]))]

  defp resend(%{"type" => type, "data" => %{"email_id" => id} = d}),
    do: plain(@resend_status, type, id, resend_to(d))

  defp resend(_), do: []

  defp resend_to(d), do: List.first(List.wrap(d["to"]))

  defp resend_bounce(%{"type" => t}) when t in ["Transient", "Undetermined"], do: "soft"
  defp resend_bounce(_), do: "hard"

  defp sendgrid(%{"event" => event, "sg_message_id" => sg} = e) when is_binary(sg) do
    # `sg_message_id` is the `x-message-id` the send returned plus `.filter…`
    id = sg |> String.split(".", parts: 2) |> hd()
    sendgrid_event(event, e, id, e["email"])
  end

  defp sendgrid(_), do: []

  defp sendgrid_event("bounce", e, id, to),
    do: [ev(id, "bounced", to, if(e["type"] == "blocked", do: "soft", else: "hard"))]

  defp sendgrid_event("dropped", _e, id, to), do: [ev(id, "bounced", to, "soft")]

  defp sendgrid_event("open", e, id, to) do
    @sendgrid_status
    |> plain("open", id, to)
    |> opened(%{
      flag: MachineOpen.flag(e["sg_machine_open"]),
      user_agent: e["useragent"],
      ip: e["ip"],
      opened_at: e["timestamp"]
    })
  end

  defp sendgrid_event(event, _e, id, to), do: plain(@sendgrid_status, event, id, to)

  defp mailgun(%{"event" => "failed"} = e) do
    kind = if e["severity"] == "permanent", do: "hard", else: "soft"
    [ev(mailgun_id(e), "bounced", e["recipient"], kind)]
  end

  defp mailgun(%{"event" => "opened"} = e) do
    @mailgun_status
    |> plain("opened", mailgun_id(e), e["recipient"])
    |> opened(%{
      flag: MachineOpen.flag(e["machine-open"] || get_in(e, ["client-info", "bot"])),
      user_agent: get_in(e, ["client-info", "user-agent"]),
      ip: e["ip"],
      opened_at: e["timestamp"]
    })
  end

  defp mailgun(%{"event" => event} = e),
    do: plain(@mailgun_status, event, mailgun_id(e), e["recipient"])

  defp mailgun(_), do: []

  defp mailgun_id(e), do: get_in(e, ["message", "headers", "message-id"])

  # an open's facts for `MachineOpen.machine?/1`: the provider's time (ISO 8601 or unix seconds) as a DateTime
  defp opened(events, facts) do
    facts = Map.put(facts, :opened_at, time(facts[:opened_at]))
    Enum.map(events, &Map.put(&1, :open, facts))
  end

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp time(n) when is_number(n) and n > 0, do: DateTime.from_unix!(trunc(n * 1000), :millisecond)
  defp time(_), do: nil

  defp ev(id, status, email, bounce \\ nil),
    do: %{
      id: id && Email.strip(to_string(id)),
      status: status,
      email: email,
      bounce: bounce
    }

  # --- apply -------------------------------------------------------------------------------------------------------

  defp apply_event(c, e) do
    d = if is_binary(e.id) and e.id != "", do: Deliveries.by_provider_id(c.id, e.id)
    suppress(c, d, e)

    case d do
      %{status: s} when s == e.status ->
        if e.status in ~w(opened clicked), do: Deliveries.repeat(d, e.status, log(d, e))
        false

      %{status: s} when e.status == "opened" and s in ~w(clicked unsubscribed complained) ->
        Deliveries.repeat(d, "opened", log(d, e))
        false

      %{} ->
        Deliveries.transition(d, e.status, e.bounce, %{}, log(d, e))
        true

      nil ->
        false
    end
  end

  # the analytics extras of an open: whether a proxy fetched it (22 §6.2)
  defp log(d, %{status: "opened", open: facts}),
    do: %{machine_open: MachineOpen.machine?(Map.put(facts, :delivered_at, delivered_at(d)))}

  defp log(_d, _e), do: %{}

  # when the message reached the inbox: the `delivered` entry of its history, else the send time
  defp delivered_at(d) do
    entry = Enum.find(List.wrap(d.history), &match?(%{"status" => "delivered"}, &1))

    case entry && DateTime.from_iso8601(entry["at"] || "") do
      {:ok, dt, _} -> dt
      _ -> d.sent_at
    end
  end

  defp suppress(c, d, e) do
    reason = suppress_reason(e)
    address = suppress_address(d, e)
    if reason && address, do: Suppressions.add(c.env_id, "email", address, reason)
  end

  defp suppress_reason(%{status: "bounced", bounce: "hard"}), do: "hard_bounce"
  defp suppress_reason(%{status: "complained"}), do: "complaint"
  defp suppress_reason(%{status: "unsubscribed"}), do: "unsubscribe_all"
  defp suppress_reason(_e), do: nil

  defp suppress_address(%{address_hash: h}, _e) when is_binary(h), do: {:hash, h}
  defp suppress_address(_d, %{email: email}) when is_binary(email) and email != "", do: email
  defp suppress_address(_d, _e), do: nil
end
