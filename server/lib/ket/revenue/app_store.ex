defmodule Ket.Revenue.AppStore do
  @moduledoc """
  App Store Server Notifications V2: the body `{"signedPayload": "<JWS>"}` is verified at the edge
  (`Ket.Revenue.JWS.verify_x5c/2` against Apple Root CA - G3, bundled at `priv/revenue/AppleRootCA-G3.pem`;
  `config :ket, Ket.Revenue, apple_roots: [der, ...]` replaces it), then `data.signedTransactionInfo` and
  `data.signedRenewalInfo` are verified the same way. A notification for another `bundleId` is rejected (401); one
  for the other `environment` (Sandbox vs Production) is acknowledged and ignored.

  | notificationType (subtype) | revenue event |
  |---|---|
  | `SUBSCRIBED` (`INITIAL_BUY`, `RESUBSCRIBE`) | `trial_start` (free-trial offer) or `purchase` |
  | `DID_RENEW` | `trial_convert` (the stored state was a trial), `upgrade` / `downgrade` (product changed at renewal), else `renewal` |
  | `DID_CHANGE_RENEWAL_PREF` (`UPGRADE`) | `upgrade` (takes effect now); a `DOWNGRADE` takes effect at the next renewal (`update` now) |
  | `DID_CHANGE_RENEWAL_STATUS` | `cancellation` (`AUTO_RENEW_DISABLED`) / `uncancellation` |
  | `DID_FAIL_TO_RENEW` | `billing_issue` (MRR kept through billing retry and grace) |
  | `EXPIRED`, `GRACE_PERIOD_EXPIRED`, `REVOKE` | `expiration`, MRR 0 |
  | `REFUND` | `refund` of the transaction price; MRR 0 when the refunded period is the current one |
  | `REFUND_REVERSED` | `refund_reversal` |
  | `ONE_TIME_CHARGE` | one-time `purchase` |
  | others (`TEST`, `CONSUMPTION_REQUEST`, `RENEWAL_EXTENDED`, ...) | nothing |

  Amounts: `price` is in milliunits of `currency`. The subscription is `originalTransactionId`; the Ket user is
  `appAccountToken` (the app sets it to the user's id, a UUID), else the subscription. The period comes from
  `config.products[productId]`, else it is inferred from `purchaseDate`..`expiresDate` of a paid transaction.
  `storefront` (ISO alpha-3) becomes the alpha-2 `country`. The event key is `notificationUUID`.
  """
  alias Ket.Revenue.{Countries, JWS, Money, Record}

  @root_file Path.expand("../../../priv/revenue/AppleRootCA-G3.pem", __DIR__)
  @external_resource @root_file
  @root_der @root_file |> File.read!() |> :public_key.pem_decode() |> Enum.map(&elem(&1, 1))

  @doc "The trusted root DERs."
  def roots, do: Keyword.get(Application.get_env(:ket, Ket.Revenue, []), :apple_roots, @root_der)

  @doc """
  Verifies a notification body for `src`: `{:ok, payload}` (`notification`, `transaction`, `renewal`) or
  `{:error, reason}`; `{:ok, :ignore}` for the other environment.
  """
  @spec verify(Ket.Revenue.Source.t(), binary()) :: {:ok, map() | :ignore} | {:error, atom()}
  def verify(src, body) do
    roots = roots()

    with {:ok, %{"signedPayload" => jws}} <- Jason.decode(body),
         {:ok, n} <- JWS.verify_x5c(jws, roots),
         data = n["data"] || %{},
         true <- data["bundleId"] == src.config["bundle_id"] || {:error, :wrong_bundle},
         {:ok, tx} <- signed(data["signedTransactionInfo"], roots),
         {:ok, rn} <- signed(data["signedRenewalInfo"], roots) do
      if (data["environment"] || "Production") == (src.config["environment"] || "Production"),
        do:
          {:ok,
           %{
             "notification" =>
               Map.put(n, "data", Map.drop(data, ~w(signedTransactionInfo signedRenewalInfo))),
             "transaction" => tx,
             "renewal" => rn
           }},
        else: {:ok, :ignore}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :malformed}
    end
  end

  defp signed(nil, _roots), do: {:ok, %{}}
  defp signed(jws, roots), do: JWS.verify_x5c(jws, roots)

  @doc "The provider idempotency id of a verified payload."
  def delivery_id(%{"notification" => %{"notificationUUID" => id}}) when is_binary(id), do: id
  def delivery_id(_), do: nil

  @doc "Normalizes a verified payload; `state` is the stored `Ket.Revenue.Subscription` (or nil)."
  @spec normalize(Ket.Revenue.Source.t(), map(), Ket.Revenue.Subscription.t() | nil) ::
          Record.normalized()
  def normalize(src, %{"notification" => n, "transaction" => tx} = p, state) do
    f = facts(src, n, tx)

    case spec(n["notificationType"], n["subtype"], f, state, tx) do
      nil -> Record.empty()
      spec -> build(f, spec, n, p, state)
    end
  end

  def normalize(_src, _payload, _state), do: Record.empty()

  defp facts(src, n, tx) do
    ts = n["signedDate"] || System.os_time(:millisecond)
    price = if is_integer(tx["price"]), do: tx["price"] * 1000, else: 0
    trial = tx["offerDiscountType"] == "FREE_TRIAL"
    {interval, count} = period(src, tx, trial)
    one_time = n["notificationType"] == "ONE_TIME_CHARGE" or interval == "one_time"
    mrr = if one_time, do: 0, else: Money.monthly(price, interval, count)

    %{
      ts: ts,
      price: price,
      trial: trial,
      interval: if(one_time, do: "one_time", else: interval),
      count: count,
      one_time: one_time,
      mrr: mrr,
      current: current(tx, ts, trial, mrr),
      product: tx["productId"] || "",
      user: user(tx)
    }
  end

  # the MRR now: the paid period still runs
  defp current(%{"expiresDate" => exp}, ts, false, mrr) when is_integer(exp) and exp > ts, do: mrr
  defp current(_tx, _ts, _trial, _mrr), do: 0

  # {kind, cash, MRR after (nil: no change), status}
  defp spec("SUBSCRIBED", _, %{trial: true}, _state, _tx), do: {"trial_start", 0, 0, "trialing"}
  defp spec("SUBSCRIBED", _, f, _state, _tx), do: {"purchase", f.price, f.mrr, "active"}

  defp spec("DID_RENEW", _, f, state, _tx),
    do: {renew_kind(state, f.product, f.mrr), f.price, f.mrr, "active"}

  defp spec("DID_CHANGE_RENEWAL_PREF", "UPGRADE", f, _state, _tx),
    do: {"upgrade", f.price, f.mrr, "active"}

  defp spec("DID_CHANGE_RENEWAL_PREF", _, _f, _state, _tx), do: {"update", 0, nil, nil}

  defp spec("DID_CHANGE_RENEWAL_STATUS", "AUTO_RENEW_DISABLED", f, _state, _tx),
    do: {"cancellation", 0, f.current, status(f.trial)}

  defp spec("DID_CHANGE_RENEWAL_STATUS", _, f, _state, _tx),
    do: {"uncancellation", 0, f.current, status(f.trial)}

  # billing retry starts at expiry, so the transaction's period is over: the MRR stays as it was (no state change)
  defp spec("DID_FAIL_TO_RENEW", _, _f, _state, _tx), do: {"billing_issue", 0, nil, "past_due"}

  defp spec(t, _, _f, _state, _tx) when t in ~w(EXPIRED GRACE_PERIOD_EXPIRED),
    do: {"expiration", 0, 0, "expired"}

  defp spec("REVOKE", _, _f, _state, _tx), do: {"expiration", 0, 0, "revoked"}
  defp spec("REFUND", _, f, _state, tx), do: {"refund", -f.price, refund_mrr(tx), "refunded"}
  defp spec("REFUND_REVERSED", _, f, _state, _tx), do: {"refund_reversal", f.price, nil, nil}
  defp spec("ONE_TIME_CHARGE", _, f, _state, _tx), do: {"purchase", f.price, nil, "paid"}
  defp spec(_type, _sub, _f, _state, _tx), do: nil

  defp build(f, {kind, amount, mrr_after, st}, n, p, state) do
    tx = p["transaction"]
    sid = if f.one_time, do: "", else: tx["originalTransactionId"] || ""
    customer = f.user || tx["originalTransactionId"]

    ev =
      Record.event(%{
        kind: kind,
        ts: f.ts,
        key: "app_store:" <> n["notificationUUID"],
        customer_id: customer,
        subscription_id: sid,
        transaction_id: tx["transactionId"],
        app_user_id: f.user,
        product: f.product,
        plan: tx["subscriptionGroupIdentifier"],
        interval: f.interval,
        interval_count: f.count,
        quantity: tx["quantity"],
        currency: tx["currency"],
        amount_micros: amount,
        has_mrr: mrr_after != nil and not f.one_time,
        mrr_micros: mrr_after,
        status: st,
        is_trial: f.trial,
        period_start: tx["purchaseDate"],
        period_end: tx["expiresDate"],
        country: Countries.alpha2(tx["storefront"]),
        platform: "ios",
        properties: %{
          "notification_type" => n["notificationType"],
          "subtype" => n["subtype"],
          "environment" => tx["environment"],
          "auto_renew_product" => get_in(p, ["renewal", "autoRenewProductId"])
        }
      })

    links =
      if f.user,
        do: [
          %{customer_id: customer, app_user_id: f.user, country: nil, origin: "app_account_token"}
        ],
        else: []

    states =
      if sid != "" and mrr_after != nil,
        do: [state_row(f, sid, customer, tx, amount, mrr_after, st, state)],
        else: []

    %{events: [ev], links: links, states: states}
  end

  defp state_row(f, sid, customer, tx, amount, mrr_after, st, state) do
    kept = if state, do: state.last_amount_micros, else: 0

    %{
      key: sid,
      root: sid,
      customer_id: customer,
      app_user_id: f.user,
      product: f.product,
      currency: tx["currency"],
      mrr_micros: mrr_after,
      last_amount_micros: if(amount > 0, do: amount, else: kept),
      is_trial: f.trial,
      status: st,
      last_ts: f.ts
    }
  end

  defp status(true), do: "trialing"
  defp status(false), do: "active"

  defp renew_kind(%{is_trial: true}, _product, _mrr), do: "trial_convert"

  defp renew_kind(%{product: old, mrr_micros: before}, product, mrr) when old != product do
    cond do
      mrr > before -> "upgrade"
      mrr < before -> "downgrade"
      true -> "renewal"
    end
  end

  defp renew_kind(_state, _product, _mrr), do: "renewal"

  # a refund of the period still running revokes the subscription; an older period's refund does not
  defp refund_mrr(%{"expiresDate" => exp, "revocationDate" => rev})
       when is_integer(exp) and is_integer(rev) and exp > rev,
       do: 0

  defp refund_mrr(_tx), do: nil

  defp period(src, tx, trial) do
    cond do
      tx["type"] in ["Consumable", "Non-Consumable"] -> {"one_time", 1}
      p = Money.period((src.config["products"] || %{})[tx["productId"]]) -> p
      trial -> {"month", 1}
      p = Money.infer_period(tx["purchaseDate"], tx["expiresDate"]) -> p
      true -> {"month", 1}
    end
  end

  defp user(%{"appAccountToken" => t}) when is_binary(t) and t != "", do: String.downcase(t)
  defp user(_), do: nil
end
