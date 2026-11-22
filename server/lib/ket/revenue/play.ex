defmodule Ket.Revenue.Play do
  @moduledoc """
  Google Play Real-time Developer Notifications, delivered by a Pub/Sub push subscription with authentication.

  Edge (`verify/3`): `Authorization: Bearer <OIDC JWT>` signed RS256 by Google; the key comes from Google's JWKS
  (`Ket.Revenue.HTTP`, through `Ket.Egress`), cached for an hour per node and refetched at most once a minute for an
  unknown `kid`. Claims: `iss` `accounts.google.com`, `aud` = `config.audience`, `exp` / `iat` within 5 min of
  skew, and `email` = `config.service_account_email` with `email_verified` (required: any Google
  account can mint a Google-signed token for any audience). The push
  body's `message.data` (base64 JSON) must name `config.package_name`. The event key is `message.messageId`
  (Pub/Sub redelivers with the same id).

  Job (`normalize/3`): the notification carries a purchase token only, so the purchase comes from the Play Developer
  API (`Ket.Revenue.Play.API`, a behaviour; `Ket.Revenue.Play.HTTP` signs in with the source's service account):

  | notification | revenue event |
  |---|---|
  | subscription `PURCHASED` (4) | `trial_start` (free-trial offer phase), `upgrade` / `downgrade` (a `linkedPurchaseToken` replaces another purchase: same subscription, MRR compared, no amount: the proration is not reported), else `purchase` |
  | `RENEWED` (2), `RECOVERED` (1) | `trial_convert` (the stored state was a trial) or `renewal` |
  | `CANCELED` (3) | `cancellation` (MRR kept until expiry) |
  | `RESTARTED` (7) | `uncancellation` |
  | `IN_GRACE_PERIOD` (6) | `billing_issue`, MRR kept |
  | `ON_HOLD` (5), `PAUSED` (10) | `billing_issue` / `update`, MRR 0 (no access; `RECOVERED` counts as reactivation) |
  | `REVOKED` (12), `EXPIRED` (13) | `expiration`, MRR 0 |
  | `PRICE_CHANGE_*`, `DEFERRED`, ... | `update`, no MRR change |
  | one-time product `PURCHASED` | one-time `purchase` at the product's default price |
  | voided purchase | `refund` of the token's amount as of the void: its latest charge at or before the void (a replacement purchase starts at the replaced one's amount), else the last amount Ket saw (0 when unknown) |

  Order: Pub/Sub does not keep it and a retried job runs after later ones, so a notification is labelled from its own
  data. A replaced purchase Ket has no state for (its notifications are late, retrying, or predate the source) comes
  from the API, as does the purchase of a void with no state; the charges a state keeps by time price a void that
  arrives after a later renewal.

  Prices: `autoRenewingPlan.recurringPrice` (`units`, `nanos`); the charged amount of a renewal is that price. The
  period is `config.plans["<product>:<basePlanId>"]` or `config.plans["<basePlanId>"]`, else one month. The Ket user
  is `externalAccountIdentifiers.obfuscatedExternalAccountId`, else the subscription. `testPurchase` purchases are
  skipped unless `config.accept_test_purchases`.
  """
  alias Ket.Revenue.{HTTP, JWS, Money, Record}

  @skew_s 300
  @jwks_ttl_ms 3_600_000
  @refetch_ms 60_000
  @issuers ["https://accounts.google.com", "accounts.google.com"]
  # replaced purchases looked up through the API per notification (a chain of plan changes)
  @max_chain 5

  defmodule API do
    @moduledoc "The Play Developer API calls `Ket.Revenue.Play` needs (`config :ket, Ket.Revenue, play_api: Module`)."
    @callback subscription(Ket.Revenue.Source.t(), package :: String.t(), token :: String.t()) ::
                {:ok, map()} | {:error, term()}
    @callback product(Ket.Revenue.Source.t(), package :: String.t(), sku :: String.t()) ::
                {:ok, map()} | {:error, term()}
    @callback product_purchase(
                Ket.Revenue.Source.t(),
                package :: String.t(),
                sku :: String.t(),
                token :: String.t()
              ) :: {:ok, map()} | {:error, term()}
  end

  # ---- edge -----------------------------------------------------------------------------------------------------

  @doc "Verifies a push for `src`: `{:ok, payload}` (`message_id`, `notification`) or `{:error, reason}`."
  @spec verify(Ket.Revenue.Source.t(), %{String.t() => String.t()}, binary()) ::
          {:ok, map()} | {:error, atom()}
  def verify(src, headers, body) do
    with "Bearer " <> jwt <- headers["authorization"] || {:error, :missing_signature},
         {:ok, claims} <- JWS.verify_rs256(jwt, keys(JWS.kid(jwt))),
         :ok <- claims(src, claims, System.os_time(:second)),
         {:ok, %{"message" => %{"data" => data, "messageId" => mid}}} when is_binary(mid) <-
           Jason.decode(body),
         {:ok, json} <- Base.decode64(data),
         {:ok, %{} = n} <- Jason.decode(json),
         true <- n["packageName"] == src.config["package_name"] || {:error, :wrong_package} do
      {:ok, %{"message_id" => mid, "notification" => n}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :malformed}
    end
  end

  defp claims(src, c, now) do
    email = src.config["service_account_email"]

    checks = [
      {c["iss"] in @issuers, :bad_issuer},
      {c["aud"] == src.config["audience"], :bad_audience},
      {is_integer(c["exp"]) and c["exp"] + @skew_s >= now, :expired},
      {not (is_integer(c["iat"]) and c["iat"] - @skew_s > now), :not_yet_valid},
      {is_binary(email) and c["email"] == email and c["email_verified"] == true, :bad_email}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> :ok
      {_, reason} -> {:error, reason}
    end
  end

  # the JWKS, cached per node; an unknown kid refetches at most once a minute
  defp keys(kid) do
    now = System.monotonic_time(:millisecond)
    {at, keys} = :persistent_term.get({__MODULE__, :jwks}, {nil, %{}})
    age = if at, do: now - at

    if age == nil or age > @jwks_ttl_ms or (unknown?(keys, kid) and age > @refetch_ms),
      do: fetch_jwks(now, keys),
      else: keys
  end

  defp unknown?(keys, kid), do: kid != nil and not Map.has_key?(keys, kid)

  defp fetch_jwks(now, old) do
    case HTTP.json("GET", HTTP.url("google_jwks"), []) do
      {:ok, %{"keys" => list}} when is_list(list) ->
        fresh =
          for k <- list, key = JWS.rsa_key(k), is_binary(k["kid"]), into: %{}, do: {k["kid"], key}

        :persistent_term.put({__MODULE__, :jwks}, {now, fresh})
        fresh

      # a failed fetch counts as an attempt too, so the refetch backoff holds while Google is unreachable
      _ ->
        :persistent_term.put({__MODULE__, :jwks}, {now, old})
        old
    end
  end

  @doc false
  def reset_jwks, do: :persistent_term.erase({__MODULE__, :jwks})

  @doc "The provider idempotency id of a verified payload."
  def delivery_id(%{"message_id" => id}), do: id
  def delivery_id(_), do: nil

  # ---- job ------------------------------------------------------------------------------------------------------

  @doc """
  Normalizes a verified payload. `state` looks up a stored `Ket.Revenue.Subscription` by token. `{:ok, normalized}`
  or `{:error, reason}` (an API failure: the job retries).
  """
  @spec normalize(Ket.Revenue.Source.t(), map(), (String.t() ->
                                                    Ket.Revenue.Subscription.t() | nil)) ::
          {:ok, Record.normalized()} | {:error, term()}
  def normalize(src, %{"message_id" => mid, "notification" => n}, state) do
    ctx = %{
      src: src,
      key: "play:" <> mid,
      ts: to_int(n["eventTimeMillis"]) || System.os_time(:millisecond),
      pkg: n["packageName"]
    }

    cond do
      is_map(n["subscriptionNotification"]) ->
        subscription(ctx, n["subscriptionNotification"], state)

      is_map(n["oneTimeProductNotification"]) ->
        one_time(ctx, n["oneTimeProductNotification"])

      is_map(n["voidedPurchaseNotification"]) ->
        voided(ctx, n["voidedPurchaseNotification"], state)

      true ->
        {:ok, Record.empty()}
    end
  end

  defp subscription(ctx, %{"notificationType" => type, "purchaseToken" => token}, state)
       when is_integer(type) and is_binary(token) do
    with {:ok, p} <- api().subscription(ctx.src, ctx.pkg, token) do
      if p["testPurchase"] && ctx.src.config["accept_test_purchases"] != true,
        do: {:ok, Record.empty()},
        else: subscription_purchase(ctx, type, token, p, state)
    end
  end

  defp subscription(_ctx, _n, _state), do: {:ok, Record.empty()}

  defp subscription_purchase(ctx, type, token, p, state) do
    with {:ok, f} <- purchase_facts(ctx, token, p, state),
         do: {:ok, subscription_event(ctx, type, token, p, f)}
  end

  defp subscription_event(ctx, type, token, p, f) do
    {kind, cash, mrr_after, status} = spec(type, f)

    ev =
      Record.event(%{
        kind: kind,
        ts: ctx.ts,
        key: ctx.key,
        customer_id: f.customer,
        subscription_id: f.root,
        transaction_id: p["latestOrderId"],
        app_user_id: f.user,
        product: f.product,
        plan: f.base,
        interval: f.interval,
        interval_count: f.count,
        currency: f.currency,
        amount_micros: cash,
        has_mrr: mrr_after != nil,
        mrr_micros: mrr_after,
        status: status,
        is_trial: f.trial,
        period_start: iso_ms(p["startTime"]),
        period_end: iso_ms(f.line["expiryTime"]),
        country: p["regionCode"],
        platform: "android",
        properties: %{"notification_type" => type, "subscription_state" => p["subscriptionState"]}
      })

    st = %{
      key: token,
      root: f.root,
      customer_id: f.customer,
      app_user_id: f.user,
      product: f.product,
      plan: f.base,
      currency: f.currency,
      mrr_micros: mrr_after || prior(f, :mrr_micros, 0),
      last_amount_micros: if(cash > 0, do: cash, else: prior(f, :last_amount_micros, f.amount)),
      charges: if(cash > 0, do: Map.put(f.seed, Integer.to_string(ctx.ts), cash), else: f.seed),
      is_trial: f.trial,
      status: status || prior(f, :status, nil),
      last_ts: ctx.ts
    }

    %{events: [ev], links: links(f.user, f.customer, p["regionCode"]), states: [st]}
  end

  defp purchase_facts(ctx, token, p, state) do
    f = line_facts(ctx.src, List.first(p["lineItems"] || []) || %{})
    own = state.(token)
    lt = p["linkedPurchaseToken"]
    expired = p["subscriptionState"] == "SUBSCRIPTION_STATE_EXPIRED"
    user = nonempty(get_in(p, ["externalAccountIdentifiers", "obfuscatedExternalAccountId"]))

    with {:ok, linked} <- linked(ctx, lt, state, @max_chain) do
      root = root(own, linked, lt, token)
      start = iso_ms(p["startTime"])

      {:ok,
       Map.merge(f, %{
         linked: linked,
         prior: own || linked,
         root: root,
         current: if(f.trial or expired, do: 0, else: f.mrr),
         user: user,
         customer: user || root,
         # a replacement starts at the replaced purchase's amount, keyed by its own start: a void before its first
         # renewal refunds that in whichever order the notifications run
         seed:
           if(linked && start,
             do: %{Integer.to_string(start) => amount_at(linked, start)},
             else: %{}
           )
       })}
    end
  end

  # the purchase a linkedPurchaseToken replaced: its stored state, else its API purchase (its own notifications are
  # late, retrying or predate the source), so the replacement is labelled the same in any processing order
  defp linked(_ctx, nil, _state, _depth), do: {:ok, nil}

  defp linked(ctx, token, state, depth) do
    case state.(token) do
      nil -> replaced(ctx, token, state, depth)
      s -> {:ok, s}
    end
  end

  defp replaced(_ctx, _token, _state, 0), do: {:ok, nil}

  defp replaced(ctx, token, state, depth) do
    case api().subscription(ctx.src, ctx.pkg, token) do
      {:ok, p} ->
        with {:ok, up} <- linked(ctx, p["linkedPurchaseToken"], state, depth - 1),
             do: {:ok, replaced_state(ctx, token, p, up)}

      # Google drops a purchase some time after it ends: the replacement is then a plain purchase
      {:error, {:status, 404}} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp replaced_state(ctx, token, p, up) do
    f = line_facts(ctx.src, List.first(p["lineItems"] || []) || %{})

    %{
      root: (up && up.root) || p["linkedPurchaseToken"] || token,
      mrr_micros: if(f.trial, do: 0, else: f.mrr),
      last_amount_micros: f.amount,
      charges: %{},
      is_trial: f.trial,
      status: nil
    }
  end

  # the amount a void at `ts` takes back: the latest charge at or before it (a renewal processed earlier but dated
  # later does not change it), else the last amount seen
  defp amount_at(s, ts) do
    at = for {k, a} <- s.charges || %{}, t <- [String.to_integer(k)], t <= ts, do: {t, a}

    case Enum.max(at, fn -> nil end) do
      {_, a} -> a
      nil -> s.last_amount_micros
    end
  end

  defp line_facts(src, line) do
    product = line["productId"] || ""
    base = get_in(line, ["offerDetails", "basePlanId"]) || ""
    price = get_in(line, ["autoRenewingPlan", "recurringPrice"]) || %{}
    amount = Money.from_units(price["units"], price["nanos"])
    {interval, count} = period(src, product, base)

    %{
      line: line,
      product: product,
      base: base,
      currency: price["currencyCode"],
      amount: amount,
      interval: interval,
      count: count,
      mrr: Money.monthly(amount, interval, count),
      trial: is_map(get_in(line, ["offerPhase", "freeTrial"]))
    }
  end

  defp root(%{root: r}, _linked, _linked_token, _token), do: r
  defp root(nil, %{root: r}, _linked_token, _token), do: r
  defp root(nil, nil, linked_token, token), do: linked_token || token

  defp prior(%{prior: nil}, _field, default), do: default
  defp prior(%{prior: s}, field, default), do: Map.get(s, field) || default

  # {kind, cash, MRR after (nil: no change), status}
  defp spec(4, %{trial: true}), do: {"trial_start", 0, 0, "trialing"}
  defp spec(4, %{linked: %{} = l} = f), do: {change_kind(l, f.mrr), 0, f.mrr, "active"}
  defp spec(4, f), do: {"purchase", f.amount, f.mrr, "active"}

  defp spec(t, %{prior: %{is_trial: true}} = f) when t in [1, 2],
    do: {"trial_convert", f.amount, f.mrr, "active"}

  defp spec(t, f) when t in [1, 2], do: {"renewal", f.amount, f.mrr, "active"}
  defp spec(3, f), do: {"cancellation", 0, f.current, trial_status(f)}
  defp spec(7, f), do: {"uncancellation", 0, f.current, trial_status(f)}
  defp spec(6, f), do: {"billing_issue", 0, f.current, "past_due"}
  defp spec(5, _f), do: {"billing_issue", 0, 0, "on_hold"}
  defp spec(10, _f), do: {"update", 0, 0, "paused"}
  defp spec(12, _f), do: {"expiration", 0, 0, "revoked"}
  defp spec(13, _f), do: {"expiration", 0, 0, "expired"}
  defp spec(_type, _f), do: {"update", 0, nil, nil}

  defp trial_status(%{trial: true}), do: "trialing"
  defp trial_status(_), do: "active"

  defp change_kind(linked, mrr) do
    cond do
      mrr > linked.mrr_micros -> "upgrade"
      mrr < linked.mrr_micros -> "downgrade"
      true -> "update"
    end
  end

  defp links(nil, _customer, _country), do: []

  defp links(user, customer, country),
    do: [
      %{
        customer_id: customer,
        app_user_id: user,
        country: country,
        origin: "obfuscated_account_id"
      }
    ]

  defp one_time(ctx, %{"notificationType" => 1, "purchaseToken" => token, "sku" => sku})
       when is_binary(token) and is_binary(sku) do
    with {:ok, prod} <- api().product(ctx.src, ctx.pkg, sku),
         {:ok, purchase} <- api().product_purchase(ctx.src, ctx.pkg, sku, token) do
      # purchaseType 0: a license-tester purchase
      if purchase["purchaseType"] == 0 && ctx.src.config["accept_test_purchases"] != true,
        do: {:ok, Record.empty()},
        else: {:ok, one_time_event(ctx, token, sku, prod, purchase)}
    end
  end

  defp one_time(_ctx, _n), do: {:ok, Record.empty()}

  defp one_time_event(ctx, token, sku, prod, purchase) do
    price = prod["defaultPrice"] || %{}
    qty = max(to_int(purchase["quantity"]) || 1, 1)
    amount = (to_int(price["priceMicros"]) || 0) * qty
    user = nonempty(purchase["obfuscatedExternalAccountId"])
    customer = user || token

    ev =
      Record.event(%{
        kind: "purchase",
        ts: to_int(purchase["purchaseTimeMillis"]) || ctx.ts,
        key: ctx.key,
        customer_id: customer,
        transaction_id: purchase["orderId"] || token,
        app_user_id: user,
        product: sku,
        interval: "one_time",
        quantity: qty,
        currency: price["currency"],
        amount_micros: amount,
        country: purchase["regionCode"],
        platform: "android",
        status: "paid"
      })

    st = %{
      key: token,
      root: token,
      customer_id: customer,
      app_user_id: user,
      product: sku,
      currency: price["currency"],
      mrr_micros: 0,
      last_amount_micros: amount,
      is_trial: false,
      status: "paid",
      last_ts: ctx.ts
    }

    %{events: [ev], links: links(user, customer, purchase["regionCode"]), states: [st]}
  end

  @unknown %{
    root: nil,
    customer_id: nil,
    app_user_id: nil,
    product: nil,
    plan: nil,
    currency: nil,
    last_amount_micros: 0,
    charges: %{}
  }

  # the refunded amount is the token's as of the void (a voided notification carries none)
  defp voided(ctx, %{"purchaseToken" => token} = v, state) when is_binary(token) do
    with {:ok, s} <- voided_state(ctx, token, v, state) do
      s = s || %{@unknown | root: token, customer_id: token}
      {:ok, %{Record.empty() | events: [void_event(ctx, v, s)]}}
    end
  end

  defp voided(_ctx, _v, _state), do: {:ok, Record.empty()}

  # no state yet (the purchase's notifications are late or predate the source): the subscription from the API
  defp voided_state(ctx, token, v, state) do
    case {state.(token), v["productType"]} do
      {nil, 1} ->
        with {:ok, p} <- api().subscription(ctx.src, ctx.pkg, token),
             {:ok, f} <- purchase_facts(ctx, token, p, state) do
          {:ok,
           %{
             root: f.root,
             customer_id: f.customer,
             app_user_id: f.user,
             product: f.product,
             plan: f.base,
             currency: f.currency,
             last_amount_micros: prior(f, :last_amount_micros, f.amount),
             charges: f.seed
           }}
        else
          {:error, {:status, 404}} -> {:ok, nil}
          error -> error
        end

      {s, _} ->
        {:ok, s}
    end
  end

  defp void_event(ctx, v, s) do
    Record.event(%{
      kind: "refund",
      ts: ctx.ts,
      key: ctx.key,
      customer_id: s.customer_id,
      subscription_id: if(v["productType"] == 1, do: s.root, else: ""),
      transaction_id: v["orderId"],
      app_user_id: s.app_user_id,
      product: s.product,
      plan: s.plan,
      currency: s.currency,
      amount_micros: -amount_at(s, ctx.ts),
      platform: "android",
      status: "refunded",
      properties: %{"refund_type" => v["refundType"], "product_type" => v["productType"]}
    })
  end

  defp nonempty(s) when is_binary(s) and s != "", do: s
  defp nonempty(_), do: nil

  defp period(src, product, base) do
    plans = src.config["plans"] || %{}
    Money.period(plans[product <> ":" <> base]) || Money.period(plans[base]) || {"month", 1}
  end

  defp api,
    do: Keyword.get(Application.get_env(:ket, Ket.Revenue, []), :play_api, Ket.Revenue.Play.HTTP)

  defp to_int(n) when is_integer(n), do: n

  defp to_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp to_int(_), do: nil

  defp iso_ms(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp iso_ms(_), do: nil
end

defmodule Ket.Revenue.Play.HTTP do
  @moduledoc """
  `Ket.Revenue.Play.API` over HTTPS: an OAuth access token from the source's service account (a signed JWT
  assertion to the token endpoint, scope `androidpublisher`, cached per source until 5 min before it expires), then
  `purchases.subscriptionsv2.get`, `inappproducts.get` and `purchases.products.get`.
  """
  @behaviour Ket.Revenue.Play.API

  alias Ket.Revenue.{HTTP, JWS}

  @scope "https://www.googleapis.com/auth/androidpublisher"

  @impl true
  def subscription(src, pkg, token),
    do: get(src, "/applications/#{e(pkg)}/purchases/subscriptionsv2/tokens/#{e(token)}")

  @impl true
  def product(src, pkg, sku), do: get(src, "/applications/#{e(pkg)}/inappproducts/#{e(sku)}")

  @impl true
  def product_purchase(src, pkg, sku, token),
    do: get(src, "/applications/#{e(pkg)}/purchases/products/#{e(sku)}/tokens/#{e(token)}")

  defp get(src, path) do
    with {:ok, token} <- access_token(src) do
      HTTP.json("GET", HTTP.url("play") <> "/androidpublisher/v3" <> path, [
        {"authorization", "Bearer " <> token}
      ])
    end
  end

  defp access_token(%{credentials: nil}), do: {:error, :no_credentials}

  defp access_token(src) do
    now = System.os_time(:second)

    case :persistent_term.get({__MODULE__, src.id}, nil) do
      {token, exp, hash} when exp > now + 300 ->
        if hash == :erlang.phash2(src.credentials), do: {:ok, token}, else: fetch_token(src, now)

      _ ->
        fetch_token(src, now)
    end
  end

  defp fetch_token(src, now) do
    # the assertion's audience is the endpoint it is posted to; the key file's token_uri is not followed
    with {:ok, %{"client_email" => email, "private_key" => pem}} <- Jason.decode(src.credentials),
         aud = HTTP.url("google_token"),
         {:ok, assertion} <-
           JWS.sign_rs256(%{iss: email, scope: @scope, aud: aud, iat: now, exp: now + 3600}, pem),
         body =
           URI.encode_query(%{
             "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
             "assertion" => assertion
           }),
         {:ok, %{"access_token" => token} = r} <-
           HTTP.json("POST", aud, [{"content-type", "application/x-www-form-urlencoded"}], body) do
      exp = now + (r["expires_in"] || 3600)
      :persistent_term.put({__MODULE__, src.id}, {token, exp, :erlang.phash2(src.credentials)})
      {:ok, token}
    else
      {:error, _} = error -> error
      _ -> {:error, :token_failed}
    end
  end

  defp e(s), do: URI.encode_www_form(s)
end
