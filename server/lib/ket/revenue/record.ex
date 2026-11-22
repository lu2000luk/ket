defmodule Ket.Revenue.Record do
  @moduledoc """
  Normalized revenue events to WAL entries (02 §7.8). A provider module returns `t:normalized/0`: events, customer
  links (`customer_id` → app user and/or country) and App Store / Play subscription states. `write/2` then:

  1. resolves each event's Ket user: its own `app_user_id`, else the source's `revenue_customers` link, else a
     per-customer stand-in (`$rev:<rev_id>:<customer_id>`, an anonymous id). The user id is derived like an
     event's (02 §8.1), so queries resolve it with `ket_canon` and merged identities count once;
  2. converts amount and MRR to the env's reporting currency (`Ket.Revenue.Money.convert/4`; a missing rate is 0,
     `properties.fx_missing`, telemetry `[:ket, :revenue, :fx_missing]`);
  3. appends one `{:revenue, columns}` entry per event (table `revenue_events`) to the WAL, then ingests its `$revenue`
     event (table `events`: the user's timeline, trends, funnels and experiment metrics: `revenue_micros` is the
     reporting amount, `amount_micros` + `currency` the original) with `Ket.Ingest.ingest_internal/3` (historical,
     provider timestamps kept), so governance, warnings and the post-ack fan-out apply, plus a `$identify` of the
     stand-in id for every customer linked to a user for the first time: its fan-out merges the customer's earlier
     rows into the user (`Ket.Users.Identity`; the reconcile replay repairs a missed merge from the stored event);
  4. after both, stores the links and states.

  A retried job appends the same rows again: `event_key` dedupes `revenue_events` (ReplacingMergeTree, FINAL) and
  the `$revenue` uuid (a hash of env and key) dedupes `events`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Ingest.WAL
  alias Ket.Repo
  alias Ket.Revenue.{Customer, Money, Source, Subscription}

  @type normalized :: %{events: [map()], links: [map()], states: [map()]}

  @defaults %{
    kind: "update",
    ts: 0,
    key: "",
    customer_id: "",
    subscription_id: "",
    transaction_id: "",
    app_user_id: nil,
    product: "",
    plan: "",
    interval: "",
    interval_count: 0,
    quantity: 1,
    currency: "",
    amount_micros: 0,
    has_mrr: false,
    mrr_micros: 0,
    status: "",
    is_trial: false,
    period_start: 0,
    period_end: 0,
    country: "",
    platform: "",
    properties: %{}
  }
  @max_ms 10_413_791_999_999

  @doc "A normalized event with the defaults filled."
  @spec event(map()) :: map()
  def event(fields), do: Map.merge(@defaults, Map.reject(fields, fn {_, v} -> is_nil(v) end))

  @spec empty() :: normalized()
  def empty, do: %{events: [], links: [], states: []}

  @spec concat([normalized()]) :: normalized()
  def concat(list) do
    Enum.reduce(list, empty(), fn n, acc ->
      %{
        events: acc.events ++ n.events,
        links: acc.links ++ n.links,
        states: acc.states ++ n.states
      }
    end)
  end

  @doc "Writes `n` for `src` (see the module doc). `:ok` or `{:error, reason}` (the WAL refused: retry)."
  @spec write(Source.t(), normalized(), map()) :: :ok | {:error, term()}
  def write(%Source{} = src, n, settings) do
    events = Enum.reject(n.events, &(&1.key == "" or not is_integer(&1.ts)))
    ids = Enum.uniq(for(e <- events, do: e.customer_id) ++ for(l <- n.links, do: l.customer_id))
    known = customers(src, ids)
    {known, changed, merges} = link(known, n.links)
    now = System.os_time(:millisecond)

    {rows, timeline} =
      events |> Enum.map(&entries(src, settings, known, &1, now)) |> Enum.unzip()

    identifies = for {cid, user} <- merges, do: identify(src, cid, user, now)

    with :ok <- append(src.env_id, rows),
         :ok <- ingest(src.env_id, timeline ++ identifies) do
      persist(src, changed, n.states)
      :ok
    end
  end

  defp append(_env, []), do: :ok
  defp append(env, entries), do: WAL.append(env, entries)

  # the timeline events go through the ingest path (governance, warnings, WAL, identity fan-out): server-built,
  # historical and keeping their provider timestamps
  defp ingest(_env, []), do: :ok

  defp ingest(env, events) do
    case Ket.Ingest.ingest_internal(env, %{"events" => events},
           historical: true,
           trust_timestamps: true
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # ---- customers ------------------------------------------------------------------------------------------------

  defp customers(_src, []), do: %{}

  defp customers(src, ids) do
    ids = Enum.reject(ids, &(&1 == ""))

    from(c in Customer, where: c.source_id == ^src.id and c.customer_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.customer_id, &1})
  end

  # a link sets the user of a customer without one (only an explicit mapping replaces it) and fills the country
  defp link(known, links) do
    Enum.reduce(links, {known, %{}, []}, fn l, {known, changed, merges} ->
      cid = l.customer_id
      old = known[cid] || %Customer{customer_id: cid}
      new = linked(old, l)

      cond do
        cid == "" or new == old ->
          {known, changed, merges}

        new.app_user_id != old.app_user_id ->
          {Map.put(known, cid, new), Map.put(changed, cid, new),
           [{cid, new.app_user_id} | merges]}

        true ->
          {Map.put(known, cid, new), Map.put(changed, cid, new), merges}
      end
    end)
  end

  defp linked(old, l) do
    # first link wins: a later metadata or client_reference_id (end-user settable) never moves a linked customer
    take = is_binary(l.app_user_id) and is_nil(old.app_user_id)

    country = if is_binary(l[:country]), do: String.upcase(l.country), else: old.country

    if take,
      do: %{old | app_user_id: l.app_user_id, origin: l.origin, country: country},
      else: %{old | country: country}
  end

  @doc "Links `customer_id` to `user` explicitly (`Ket.Revenue.map_customer/4`)."
  @spec map_customer(Source.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def map_customer(src, cid, user) do
    old = customers(src, [cid])[cid] || %Customer{customer_id: cid}
    now = System.os_time(:millisecond)
    merges = if old.app_user_id != user, do: [{cid, user}], else: []

    persist_customer(src, %{old | app_user_id: user, origin: "explicit"})

    # the $identify (and its merge on the identity partitions, which write the app DB) runs after the Op's
    # transaction; a failure there is repaired by the reconcile replay once the event is stored
    Repo.after_commit(fn ->
      ingest(src.env_id, for({c, u} <- merges, do: identify(src, c, u, now)))
    end)
  end

  defp persist_customer(src, %Customer{} = c) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Customer,
      [
        %{
          id: Ket.ID.generate("rev"),
          env_id: src.env_id,
          source_id: src.id,
          customer_id: c.customer_id,
          app_user_id: c.app_user_id,
          country: c.country,
          origin: c.origin,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: {:replace, [:app_user_id, :country, :origin, :updated_at]},
      conflict_target: [:source_id, :customer_id]
    )
  end

  defp persist(src, changed, states) do
    Repo.transact_write(fn ->
      Enum.each(changed, fn {_, c} -> persist_customer(src, c) end)
      Enum.each(states, &state(src, &1))
      {:ok, :done}
    end)
  end

  # newer states win; an older notification delivered late keeps the stored one but adds its charges
  defp state(src, s) do
    case Repo.get_by(Subscription, source_id: src.id, key: s.key) do
      nil ->
        Repo.insert!(struct(Subscription, Map.put(s, :source_id, src.id)))

      %Subscription{last_ts: t} = old when t <= s.last_ts ->
        changes = s |> Map.delete(:key) |> Map.put(:charges, charges(old, s))
        old |> Ecto.Changeset.change(changes) |> Repo.update!()

      old ->
        if s[:charges] in [nil, %{}],
          do: old,
          else: old |> Ecto.Changeset.change(charges: charges(old, s)) |> Repo.update!()
    end
  end

  @max_charges 24

  defp charges(old, s) do
    (old.charges || %{})
    |> Map.merge(s[:charges] || %{})
    |> Enum.sort_by(fn {t, _} -> -String.to_integer(t) end)
    |> Enum.take(@max_charges)
    |> Map.new()
  end

  @doc "The stand-in distinct id of a customer without a known user."
  @spec stand_in(Source.t(), String.t()) :: String.t()
  def stand_in(src, customer_id), do: "$rev:" <> src.id <> ":" <> customer_id

  defp identify(src, cid, user, now) do
    %{
      "event" => "$identify",
      "ts" => now,
      "uuid" => uuid(src.env_id, "identify:" <> src.id <> ":" <> cid <> ":" <> user),
      "anonymous_id" => stand_in(src, cid),
      "app_user_id" => user
    }
  end

  # ---- rows -----------------------------------------------------------------------------------------------------

  defp entries(src, settings, known, e, now) do
    cust = known[e.customer_id] || %Customer{}
    who = who(src, cust, e)
    m = money(src, settings, e)
    country = nonempty(e.country) || cust.country || ""

    cols = %{
      source_id: src.id,
      provider: Atom.to_string(src.provider),
      event_key: cut(e.key, 500),
      kind: e.kind,
      ts: dt(e.ts),
      user_id: who.user,
      distinct_id: cut(who.distinct, 500),
      customer_id: cut(e.customer_id, 500),
      subscription_id: cut(e.subscription_id, 500),
      transaction_id: cut(e.transaction_id, 500),
      product: cut(e.product, 200),
      plan: cut(e.plan, 200),
      interval: e.interval,
      interval_count: clamp(e.interval_count, 0xFFFF),
      quantity: clamp(e.quantity, 0xFFFFFFFF),
      currency: cut(m.currency, 3),
      amount_micros: e.amount_micros,
      reporting_currency: m.reporting,
      reporting_amount_micros: m.amount,
      has_mrr: bit(e.has_mrr),
      mrr_micros: m.mrr,
      status: cut(e.status, 50),
      is_trial: bit(e.is_trial),
      period_start: dt(e.period_start),
      period_end: dt(e.period_end),
      country: cut(String.upcase(country), 2),
      platform: e.platform,
      properties: Jason.encode!(m.properties),
      received_at: dt(now),
      version: System.os_time(:microsecond)
    }

    {{:revenue, cols}, timeline(src, e, m, who)}
  end

  # the Ket user of an event: its own, the customer's link, else the customer's stand-in id
  defp who(src, cust, e) do
    case e.app_user_id || cust.app_user_id do
      nil ->
        anchor = nonempty(e.customer_id) || nonempty(e.subscription_id) || e.transaction_id
        id = stand_in(src, anchor)
        %{app: nil, anon: id, distinct: id, user: user(src.env_id, :anonymous, id)}

      app ->
        %{app: app, anon: nil, distinct: app, user: user(src.env_id, :app_user, app)}
    end
  end

  defp money(src, settings, e) do
    reporting = settings.reporting_currency
    currency = String.upcase(e.currency)
    {amount, miss_a} = convert(e.amount_micros, currency, reporting, settings.fx_rates)
    {mrr, miss_m} = convert(e.mrr_micros, currency, reporting, settings.fx_rates)
    missing = miss_a or miss_m

    if missing,
      do:
        :telemetry.execute([:ket, :revenue, :fx_missing], %{count: 1}, %{
          env_id: src.env_id,
          currency: currency
        })

    %{
      reporting: reporting,
      currency: currency,
      amount: amount,
      mrr: mrr,
      properties: if(missing, do: Map.put(e.properties, "fx_missing", true), else: e.properties)
    }
  end

  # the `$revenue` event of the user's timeline
  defp timeline(src, e, m, who) do
    props =
      %{
        "kind" => e.kind,
        "revenue_micros" => m.amount,
        "amount_micros" => e.amount_micros,
        "currency" => m.currency,
        "reporting_currency" => m.reporting,
        "mrr_micros" => if(e.has_mrr, do: m.mrr),
        "product" => e.product,
        "plan" => e.plan,
        "interval" => e.interval,
        "provider" => Atom.to_string(src.provider),
        "source_id" => src.id,
        "subscription_id" => e.subscription_id,
        "is_trial" => e.is_trial
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    who_fields = if who.app, do: %{"app_user_id" => who.app}, else: %{"anonymous_id" => who.anon}

    Map.merge(who_fields, %{
      "event" => "$revenue",
      "ts" => e.ts,
      "uuid" => uuid(src.env_id, e.key),
      "properties" => props
    })
  end

  defp bit(true), do: 1
  defp bit(_), do: 0

  defp convert(micros, currency, reporting, fx) do
    case Money.convert(micros, currency, reporting, fx) do
      {:ok, v} -> {v, false}
      :missing -> {0, true}
    end
  end

  defp user(env_id, kind, id) do
    {:ok, {_, bin}} = env_id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  defp uuid(env_id, key) do
    {:ok, s} = :crypto.hash(:sha256, [env_id, 0, key]) |> binary_part(0, 16) |> Ecto.UUID.load()
    s
  end

  defp dt(ms) when is_integer(ms),
    do: ms |> max(0) |> min(@max_ms) |> DateTime.from_unix!(:millisecond)

  defp dt(_), do: DateTime.from_unix!(0)

  defp clamp(n, max) when is_integer(n), do: n |> max(0) |> min(max)
  defp clamp(_, _), do: 0

  defp cut(s, n) when is_binary(s) and byte_size(s) > n, do: binary_part(s, 0, n)
  defp cut(s, _) when is_binary(s), do: s
  defp cut(_, _), do: ""

  defp nonempty(s) when is_binary(s) and s != "", do: s
  defp nonempty(_), do: nil
end
