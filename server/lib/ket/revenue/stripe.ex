defmodule Ket.Revenue.Stripe do
  @moduledoc """
  Stripe webhook events (signature: `Ket.Webhooks.Verify`, scheme `stripe`) and backfill objects to normalized
  revenue events (`Ket.Revenue.Record`).

  | Stripe event | revenue event |
  |---|---|
  | `customer.subscription.created` | `trial_start` (status `trialing`) or `subscription_start`, MRR state |
  | `customer.subscription.updated` | from `previous_attributes`: `trial_convert`, `upgrade` / `downgrade` (items changed, MRR compared), `cancellation` / `uncancellation` (`cancel_at_period_end`, `cancel_at`), `billing_issue` (to `past_due`), else `update`; MRR state |
  | `customer.subscription.deleted` | `expiration`, MRR 0 |
  | `customer.subscription.paused` / `resumed` | `update`, MRR 0 / restored |
  | `invoice.paid`, `invoice.payment_succeeded` | cash: `purchase` (`subscription_create`, one-off invoices), `renewal` (`subscription_cycle`), `proration` (`subscription_update`); one row per invoice (`stripe:inv:<id>`), so both events and the backfill dedupe |
  | `invoice.payment_failed` | `billing_issue` (no amount) |
  | `checkout.session.completed` | links `client_reference_id` to the customer; a paid `mode: payment` session without an invoice is a one-time `purchase` (with `invoice_creation` the invoice is the row) |
  | `charge.refunded` | `refund` per refund (`stripe:re:<id>`, like the backfill), negative; API versions since 2022-11-15 leave `refunds` out of the charge, so with an API key the charge's refunds are listed, else the increase of `amount_refunded` is one row |
  | `charge.dispute.created` / `closed` (won) | `chargeback` negative / `chargeback_reversal` positive; the charge's customer is looked up with the API key when there is one |
  | `customer.created` / `updated` | links `metadata.<user_metadata_key>` and the address country |

  MRR of a subscription: Σ item `unit_amount × quantity` normalized per `Ket.Revenue.Money.monthly/3`, less the
  subscription `discount` (percent, or amount per period); counted while `active`, `past_due` or `unpaid`, 0 while
  `trialing`, `paused`, `incomplete` or ended. Tiered prices (no `unit_amount`) count 0. The Ket user is
  `metadata.<user_metadata_key>` on the subscription, invoice (or its subscription details), charge or customer,
  then the customer's link. Both the pre-2025 (`invoice.subscription`, `line.price`) and the 2025 "basil" shapes
  (`invoice.parent.subscription_details`, `line.pricing.price_details`) are read.

  Backfill (`backfill_page/3`, API version pinned to `2024-06-20`): customers (links and countries), then
  subscriptions (a start or trial start at `start_date`, a trial conversion at `trial_end`, a cancellation at
  `canceled_at`, an expiration at `ended_at`, all at today's price: plan changes before the backfill are not
  known), then paid invoices and refunds. 100 objects per page and job.
  """
  alias Ket.Revenue.{HTTP, Money, Record}

  @api_version "2024-06-20"
  @paying ~w(active past_due unpaid)
  @phases ~w(customers subscriptions invoices refunds)
  @paths %{
    "customers" => "/v1/customers?limit=100",
    "subscriptions" => "/v1/subscriptions?status=all&limit=100",
    "invoices" => "/v1/invoices?status=paid&limit=100",
    "refunds" => "/v1/refunds?limit=100&expand[]=data.charge"
  }
  @reasons %{"subscription_cycle" => "renewal", "subscription_update" => "proration"}

  @doc "The provider idempotency id of a verified webhook body: the event id."
  @spec delivery_id(map()) :: String.t() | nil
  def delivery_id(%{"id" => "evt_" <> _ = id}), do: id
  def delivery_id(_), do: nil

  @doc "Normalizes one webhook event: `%{events, links, states}`, or `{:error, reason}` (an API lookup failed: retry)."
  @spec normalize(Ket.Revenue.Source.t(), map()) :: Record.normalized() | {:error, term()}
  def normalize(src, %{"type" => type, "data" => %{"object" => obj} = data} = evt)
      when is_map(obj) do
    ctx = %{
      src: src,
      key: meta_key(src),
      ts: secs(evt["created"]),
      id: evt["id"],
      prev: data["previous_attributes"] || %{}
    }

    event(type, obj, ctx)
  end

  def normalize(_src, _evt), do: Record.empty()

  defp meta_key(src), do: src.config["user_metadata_key"] || "ket_user_id"

  defp result(events, links), do: %{Record.empty() | events: events, links: links}

  # ---- events ---------------------------------------------------------------------------------------------------

  defp event("customer.subscription.created", sub, ctx) do
    kind = if sub["status"] == "trialing", do: "trial_start", else: "subscription_start"
    sub_event(sub, kind, ctx)
  end

  defp event("customer.subscription.deleted", sub, ctx),
    do: sub_event(Map.put(sub, "status", "canceled"), "expiration", ctx)

  defp event("customer.subscription.updated", sub, ctx),
    do: sub_event(sub, updated_kind(sub, ctx.prev), ctx)

  defp event("customer.subscription." <> what, sub, ctx) when what in ~w(paused resumed),
    do: sub_event(sub, "update", ctx)

  defp event(type, inv, ctx) when type in ~w(invoice.paid invoice.payment_succeeded),
    do: result(List.wrap(invoice_event(inv, ctx)), links(inv, ctx))

  defp event("invoice.payment_failed", inv, ctx) do
    ev =
      Record.event(%{
        kind: "billing_issue",
        ts: ctx.ts,
        key: "stripe:" <> ctx.id,
        customer_id: id(inv["customer"]),
        subscription_id: invoice_sub(inv),
        transaction_id: inv["id"],
        app_user_id: user(ctx, [inv, invoice_sub_meta(inv)]),
        currency: up(inv["currency"]),
        platform: "web",
        status: "past_due"
      })

    result([ev], links(inv, ctx))
  end

  defp event("checkout.session.completed", cs, ctx),
    do: result(checkout_purchase(cs, ctx), checkout_link(cs))

  defp event("charge.refunded", ch, ctx) do
    with {:ok, rows} <- refunds(ch, ctx), do: refund_events(ch, rows, ctx)
  end

  defp event("charge.dispute.created", dp, ctx),
    do: dispute(dp, ctx, "chargeback", -1, "stripe:dp:")

  defp event("charge.dispute.closed", %{"status" => "won"} = dp, ctx),
    do: dispute(dp, ctx, "chargeback_reversal", 1, "stripe:dpw:")

  defp event(type, cus, ctx) when type in ~w(customer.created customer.updated) do
    u = user(ctx, [cus])
    country = get_in(cus, ["address", "country"])

    if (u || country) && is_binary(cus["id"]),
      do:
        result([], [
          %{customer_id: cus["id"], app_user_id: u, country: country, origin: "metadata"}
        ]),
      else: Record.empty()
  end

  defp event(_type, _obj, _ctx), do: Record.empty()

  defp refund_events(ch, rows, ctx) do
    cur = up(ch["currency"])

    events =
      for {key, amount, ts} <- rows do
        Record.event(%{
          kind: "refund",
          ts: ts,
          key: key,
          customer_id: id(ch["customer"]),
          transaction_id: ch["id"],
          app_user_id: user(ctx, [ch]),
          currency: cur,
          amount_micros: -Money.from_minor(amount, cur),
          country: get_in(ch, ["billing_details", "address", "country"]),
          platform: "web",
          status: "refunded"
        })
      end

    result(events, links(ch, ctx))
  end

  defp checkout_link(cs) do
    case {id(cs["customer"]), nonempty(cs["client_reference_id"])} do
      {c, u} when c != "" and is_binary(u) ->
        [%{customer_id: c, app_user_id: u, country: nil, origin: "client_reference_id"}]

      _ ->
        []
    end
  end

  # a paid one-time Checkout payment (subscriptions, and payments with `invoice_creation`, count from their invoices)
  defp checkout_purchase(%{"invoice" => inv}, _ctx)
       when (is_binary(inv) and inv != "") or is_map(inv),
       do: []

  defp checkout_purchase(
         %{"mode" => "payment", "payment_status" => "paid", "amount_total" => a} = cs,
         ctx
       )
       when is_integer(a) and a > 0 do
    cur = up(cs["currency"])

    [
      Record.event(%{
        kind: "purchase",
        ts: ctx.ts,
        key: "stripe:cs:" <> cs["id"],
        customer_id: id(cs["customer"]),
        transaction_id: id(cs["payment_intent"]),
        app_user_id: nonempty(cs["client_reference_id"]) || user(ctx, [cs]),
        interval: "one_time",
        currency: cur,
        amount_micros: Money.from_minor(a, cur),
        country: get_in(cs, ["customer_details", "address", "country"]),
        platform: "web",
        status: "paid"
      })
    ]
  end

  defp checkout_purchase(_cs, _ctx), do: []

  # one row per refund (keyed like the backfill's), else the increase of `amount_refunded`
  defp refunds(ch, ctx) do
    case {get_in(ch, ["refunds", "data"]), ctx.src, ch["id"]} do
      {[_ | _] = rs, _, _} ->
        {:ok, refund_rows(rs, ctx)}

      {_, %{api_key: key}, cid} when is_binary(key) and is_binary(cid) ->
        charge_refunds(cid, ctx)

      # shortcut: without an API key there is no backfill to collide with; a key added later can double these
      _ ->
        total = ch["amount_refunded"] || 0
        delta = total - (ctx.prev["amount_refunded"] || 0)
        {:ok, if(delta > 0, do: [{"stripe:chr:#{ch["id"]}:#{total}", delta, ctx.ts}], else: [])}
    end
  end

  defp charge_refunds(cid, ctx) do
    case get(ctx.src, "/v1/refunds?charge=" <> URI.encode_www_form(cid) <> "&limit=100") do
      {:ok, %{"data" => rs}} when is_list(rs) -> {:ok, refund_rows(rs, ctx)}
      {:ok, _} -> {:error, :bad_response}
      error -> error
    end
  end

  defp refund_rows(rs, ctx) do
    for %{"id" => rid, "amount" => a} = r <- rs,
        r["status"] in [nil, "succeeded", "pending"],
        do: {"stripe:re:" <> rid, a, secs(r["created"]) || ctx.ts}
  end

  defp dispute(dp, ctx, kind, sign, prefix) do
    cur = up(dp["currency"])
    charge = charge(ctx.src, id(dp["charge"]))

    ev =
      Record.event(%{
        kind: kind,
        ts: ctx.ts,
        key: prefix <> dp["id"],
        customer_id: id(charge["customer"]),
        transaction_id: id(dp["charge"]),
        app_user_id: user(ctx, [charge]),
        currency: cur,
        amount_micros: sign * Money.from_minor(dp["amount"], cur),
        platform: "web",
        status: dp["status"]
      })

    result([ev], [])
  end

  # ---- subscriptions --------------------------------------------------------------------------------------------

  defp sub_event(sub, kind, ctx),
    do: result([state_event(sub, kind, ctx.ts, "stripe:" <> ctx.id, ctx)], links(sub, ctx))

  defp updated_kind(sub, prev) do
    Enum.find_value(
      [&trial_kind/2, &items_kind/2, &cancel_kind/2, &billing_kind/2],
      "update",
      & &1.(sub, prev)
    )
  end

  defp trial_kind(sub, %{"status" => "trialing"}),
    do: if(sub["status"] in @paying, do: "trial_convert")

  defp trial_kind(_sub, _prev), do: nil

  defp items_kind(sub, %{"items" => %{} = old}) do
    before = items(old, sub).mrr
    now = items(sub["items"], sub).mrr

    cond do
      now > before -> "upgrade"
      now < before -> "downgrade"
      true -> "update"
    end
  end

  defp items_kind(_sub, _prev), do: nil

  defp cancel_kind(%{"cancel_at_period_end" => true}, %{"cancel_at_period_end" => false}),
    do: "cancellation"

  defp cancel_kind(%{"cancel_at_period_end" => false}, %{"cancel_at_period_end" => true}),
    do: "uncancellation"

  defp cancel_kind(sub, %{"cancel_at" => was}) do
    case {was, sub["cancel_at"]} do
      {nil, at} when at != nil -> "cancellation"
      {was, nil} when was != nil -> "uncancellation"
      _ -> nil
    end
  end

  defp cancel_kind(_sub, _prev), do: nil

  defp billing_kind(%{"status" => "past_due"}, %{"status" => _}), do: "billing_issue"
  defp billing_kind(_sub, _prev), do: nil

  defp state_event(sub, kind, ts, key, ctx) do
    i = items(sub["items"], sub)
    status = sub["status"] || ""
    customer = if is_map(sub["customer"]), do: sub["customer"]

    Record.event(%{
      kind: kind,
      ts: ts,
      key: key,
      customer_id: id(sub["customer"]),
      subscription_id: sub["id"],
      app_user_id: user(ctx, [sub, customer]),
      product: i.product,
      plan: i.plan,
      interval: i.interval,
      interval_count: i.count,
      quantity: i.quantity,
      currency: i.currency,
      has_mrr: true,
      mrr_micros: if(status in @paying, do: discounted(i, sub), else: 0),
      status: status,
      is_trial: status == "trialing",
      period_start: secs(sub["current_period_start"]),
      period_end: secs(sub["current_period_end"]),
      country: customer && get_in(customer, ["address", "country"]),
      platform: "web"
    })
  end

  # Σ item MRR; the first item names product, plan and interval
  defp items(%{"data" => list}, sub) when is_list(list) do
    cur = up(sub["currency"])

    parts =
      for item <- list,
          price = item["price"] || item["plan"],
          is_map(price),
          do: item_part(item, price, cur)

    first =
      List.first(parts) ||
        %{price: %{}, interval: "", count: 0, qty: 1}

    %{
      currency: cur,
      mrr: parts |> Enum.map(& &1.mrr) |> Enum.sum(),
      product: id(first.price["product"]),
      plan: nonempty(first.price["nickname"]) || id(first.price["id"]),
      interval: first.interval,
      count: first.count,
      quantity: first.qty
    }
  end

  defp items(_items, sub), do: items(%{"data" => []}, sub)

  defp item_part(item, price, cur) do
    {interval, count} = recurring(price)
    qty = if is_integer(item["quantity"]), do: item["quantity"], else: 1
    # multiply before rounding: a sub-cent unit_amount_decimal × many seats is real money
    micros = Money.from_minor(round(unit_amount(price) * qty), up(price["currency"] || cur))

    %{
      price: price,
      interval: interval,
      count: count,
      qty: qty,
      mrr: Money.monthly(micros, interval, count)
    }
  end

  defp recurring(%{"recurring" => %{"interval" => i} = r}), do: {i, r["interval_count"] || 1}

  defp recurring(%{"interval" => i} = plan) when is_binary(i),
    do: {i, plan["interval_count"] || 1}

  defp recurring(_), do: {"one_time", 1}

  defp unit_amount(%{"unit_amount" => n}) when is_integer(n), do: n
  defp unit_amount(%{"amount" => n}) when is_integer(n), do: n

  defp unit_amount(%{"unit_amount_decimal" => d}) when is_binary(d) do
    case Float.parse(d) do
      {f, _} -> f
      :error -> 0
    end
  end

  defp unit_amount(_), do: 0

  defp discounted(i, %{"discount" => %{"coupon" => %{"percent_off" => p}}}) when is_number(p),
    do: max(round(i.mrr * (100 - p) / 100), 0)

  defp discounted(i, %{"discount" => %{"coupon" => %{"amount_off" => a} = c}} = sub)
       when is_integer(a) do
    off =
      Money.monthly(
        Money.from_minor(a, up(c["currency"] || sub["currency"])),
        i.interval,
        i.count
      )

    max(i.mrr - off, 0)
  end

  defp discounted(i, _sub), do: i.mrr

  # ---- invoices -------------------------------------------------------------------------------------------------

  defp invoice_event(%{"amount_paid" => amount, "id" => iid} = inv, ctx)
       when is_integer(amount) and amount > 0 do
    cur = up(inv["currency"])
    line = List.first(get_in(inv, ["lines", "data"]) || []) || %{}
    price = line_price(line)
    sub = invoice_sub(inv)
    {interval, count} = line_period(sub, price)

    Record.event(%{
      kind: Map.get(@reasons, inv["billing_reason"], "purchase"),
      ts: secs(get_in(inv, ["status_transitions", "paid_at"])) || ctx.ts,
      key: "stripe:inv:" <> iid,
      customer_id: id(inv["customer"]),
      subscription_id: sub,
      transaction_id: nonempty(id(inv["charge"])) || iid,
      app_user_id: user(ctx, [inv, invoice_sub_meta(inv)]),
      product: id(price["product"]),
      plan: nonempty(price["nickname"]) || id(price["id"]),
      interval: interval,
      interval_count: count,
      quantity: line["quantity"],
      currency: cur,
      amount_micros: Money.from_minor(amount, cur),
      period_start: secs(get_in(line, ["period", "start"])),
      period_end: secs(get_in(line, ["period", "end"])),
      country: get_in(inv, ["customer_address", "country"]),
      platform: "web",
      status: "paid"
    })
  end

  defp invoice_event(_inv, _ctx), do: nil

  # a subscription line without its price's recurrence (2025 shape) leaves the period unknown
  defp line_period(nil, _price), do: {"one_time", 1}
  defp line_period(_sub, %{"recurring" => %{}} = price), do: recurring(price)
  defp line_period(_sub, %{"interval" => i} = price) when is_binary(i), do: recurring(price)
  defp line_period(_sub, _price), do: {"", 0}

  defp line_price(%{"price" => %{} = p}), do: p
  defp line_price(%{"plan" => %{} = p}), do: p

  defp line_price(%{"pricing" => %{"price_details" => d}}) when is_map(d),
    do: %{"id" => d["price"], "product" => d["product"]}

  defp line_price(_), do: %{}

  defp invoice_sub(inv) do
    nonempty(id(inv["subscription"])) ||
      nonempty(id(get_in(inv, ["parent", "subscription_details", "subscription"])))
  end

  defp invoice_sub_meta(%{"subscription_details" => %{} = d}), do: d
  defp invoice_sub_meta(%{"parent" => %{"subscription_details" => %{} = d}}), do: d
  defp invoice_sub_meta(%{"subscription" => %{} = s}), do: s
  defp invoice_sub_meta(_inv), do: nil

  # ---- users, links ---------------------------------------------------------------------------------------------

  defp user(ctx, objs) do
    Enum.find_value(objs, fn
      %{"metadata" => %{} = m} -> nonempty(m[ctx.key])
      _ -> nil
    end)
  end

  defp links(obj, ctx) do
    cus = if is_map(obj["customer"]), do: obj["customer"]
    c = id(obj["customer"])
    u = user(ctx, [obj, cus, obj["subscription_details"]])

    country =
      get_in(obj, ["customer_address", "country"]) || (cus && get_in(cus, ["address", "country"]))

    if c != "" and (u || country),
      do: [%{customer_id: c, app_user_id: u, country: country, origin: "metadata"}],
      else: []
  end

  # a dispute names its charge only; with an API key the charge gives the customer
  defp charge(%{api_key: key} = src, ch_id) when is_binary(key) and ch_id != "" do
    case get(src, "/v1/charges/" <> URI.encode_www_form(ch_id)) do
      {:ok, ch} -> ch
      _ -> %{}
    end
  end

  defp charge(_src, _ch_id), do: %{}

  # ---- backfill -------------------------------------------------------------------------------------------------

  @doc """
  One backfill page of `phase` (`customers`, `subscriptions`, `invoices`, `refunds`) after `cursor`: `{:ok,
  normalized, next}` where `next` is `{phase, cursor}` of the following page or `:done`.
  """
  @spec backfill_page(Ket.Revenue.Source.t(), String.t(), String.t() | nil) ::
          {:ok, Record.normalized(), {String.t(), String.t() | nil} | :done} | {:error, term()}
  def backfill_page(src, phase, cursor) when phase in @phases do
    path =
      @paths[phase] <> if(cursor, do: "&starting_after=" <> URI.encode_www_form(cursor), else: "")

    case get(src, path) do
      {:ok, %{"data" => list} = page} when is_list(list) ->
        ctx = %{src: src, key: meta_key(src), ts: nil, id: nil, prev: %{}}
        n = list |> Enum.map(&backfill(phase, &1, ctx)) |> Record.concat()
        {:ok, n, next(phase, page, list)}

      {:ok, _} ->
        {:error, :bad_response}

      error ->
        error
    end
  end

  @doc "The first backfill phase."
  def first_phase, do: hd(@phases)

  defp next(phase, %{"has_more" => true}, [_ | _] = list), do: {phase, List.last(list)["id"]}

  defp next(phase, _page, _list) do
    case Enum.drop_while(@phases, &(&1 != phase)) do
      [_, following | _] -> {following, nil}
      _ -> :done
    end
  end

  defp backfill("customers", cus, ctx), do: event("customer.created", cus, ctx)

  defp backfill("subscriptions", sub, ctx) do
    k = &"stripe:bf:sub:#{sub["id"]}:#{&1}"
    st = &state_event(Map.put(sub, "status", &1), &2, &3, &4, ctx)

    start =
      if sub["trial_start"],
        do: st.("trialing", "trial_start", secs(sub["trial_start"]), k.("trial")),
        else: st.("active", "subscription_start", secs(sub["start_date"]), k.("start"))

    events =
      [start] ++
        List.wrap(
          if converted?(sub),
            do: st.("active", "trial_convert", secs(sub["trial_end"]), k.("convert"))
        ) ++
        List.wrap(
          if canceling?(sub),
            do: st.(sub["status"], "cancellation", secs(sub["canceled_at"]), k.("cancel"))
        ) ++
        List.wrap(
          if ended?(sub), do: st.("canceled", "expiration", secs(sub["ended_at"]), k.("end"))
        )

    result(events, links(sub, ctx))
  end

  defp backfill("invoices", inv, ctx) do
    ctx = %{ctx | ts: secs(inv["created"])}
    result(List.wrap(invoice_event(inv, ctx)), links(inv, ctx))
  end

  defp backfill("refunds", %{"charge" => %{} = ch} = re, ctx) do
    event("charge.refunded", Map.put(ch, "refunds", %{"data" => [re]}), %{
      ctx
      | ts: secs(re["created"])
    })
  end

  defp backfill("refunds", _re, _ctx), do: Record.empty()

  # the trial ended in a paid state (not ended at or before the trial end)
  defp converted?(sub) do
    trial_end = secs(sub["trial_end"])
    ended = secs(sub["ended_at"])

    sub["trial_start"] != nil and trial_end != nil and trial_end <= System.os_time(:millisecond) and
      sub["status"] != "trialing" and not (ended != nil and ended <= trial_end)
  end

  defp canceling?(sub),
    do:
      sub["cancel_at_period_end"] == true and sub["status"] in @paying and
        sub["canceled_at"] != nil

  defp ended?(sub),
    do: sub["status"] in ~w(canceled incomplete_expired) and sub["ended_at"] != nil

  defp get(src, path) do
    HTTP.json("GET", HTTP.url("stripe") <> path, [
      {"authorization", "Bearer " <> src.api_key},
      {"stripe-version", @api_version}
    ])
  end

  # ---- helpers --------------------------------------------------------------------------------------------------

  defp id(%{"id" => id}) when is_binary(id), do: id
  defp id(id) when is_binary(id), do: id
  defp id(_), do: ""

  defp nonempty(s) when is_binary(s) and s != "", do: s
  defp nonempty(_), do: nil

  defp up(s) when is_binary(s), do: String.upcase(s)
  defp up(_), do: ""

  defp secs(n) when is_integer(n), do: n * 1000
  defp secs(_), do: nil
end
