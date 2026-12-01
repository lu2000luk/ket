defmodule Ket.AI.Budgets do
  @moduledoc """
  Budgets, rate limits and virtual key policy for the AI proxy (04 §10.2–§10.4).

  Rows: `Ket.AI.Budget` (`ai_budgets`), `Ket.AI.RateLimit` (`ai_rate_limits`), `Ket.AI.VirtualKey`
  (`ai_virtual_key_settings`). `compile/1` turns an environment's rows into the `limits` part of the AI snapshot
  (`Ket.AI.Snapshot`), so the hot path reads no database: every write here flushes the snapshot on every node.

  The request path, in the request process:

    1. `admit/2` before the provider call: budgets (soft: the live spend counters of `Ket.AI.Spend` in the budget's
       window; strict: also a reservation of the request's worst case on this node's share of what is left), then
       rate limits (rolling-minute rpm/tpm and in-flight concurrency, each node enforcing `limit ÷ ai nodes`,
       `global` limits in Valkey through `Ket.AI.Budgets.Global`). It returns an admission (with an optional
       `downgrade` model and the `ratelimit-*` headers) or a `budget_exceeded` (402) / `rate_limited` (429) error
       with its headers.
    2. `settle/2` when usage is known: corrects the tpm buckets from the estimate to the real tokens.
    3. `release/1` in an `after`: frees concurrency slots and strict reservations (a crashed request is covered by
       `Ket.AI.Budgets.Concurrency`).
    4. `after_request/2` (from `Ket.AI.Observe.record/1`, after the spend counters moved): sends
       `ai.budget.threshold` once per budget, measured id, window and threshold crossed.

  Budget scopes measure: `env` the env counter, `key`/`user` that id's counter (NULL `scope_id` = the request's own
  key or user), `alias` the alias counter, `cohort` the request user's counter when the user is a member (the
  membership is cached for a minute and looked up in the background; until it is known the budget does not apply).
  A virtual key's `budget_id` applies on that key's requests whatever its scope says the env would match.
  """
  import Ecto.Query
  require Logger

  alias Ket.AI.{Budget, RateLimit, Snapshot, Spend, VirtualKey, Window}
  alias Ket.AI.Budgets.{Concurrency, Global}
  alias Ket.{Error, Repo}

  @limits :ket_ai_limits
  @inflight :ket_ai_inflight
  @cohort_ttl_ms 60_000
  # threshold alerts per budget and window: bounds marks and jobs when each key or user is measured on its own
  @alert_cap 1_000
  # output estimate ceilings (no per-model catalog yet): a client max_tokens cannot reserve a shared limit away
  @max_out 131_072
  @vk_max_out 32_768
  @system %Ket.Actor{kind: :system, id: "system"}

  @type admission :: %{
          held: [term()],
          reserved: [{term(), non_neg_integer(), non_neg_integer()}],
          rpm: [{term(), non_neg_integer()}],
          tpm: [{term(), non_neg_integer()}],
          downgrade: String.t() | nil,
          budget_id: String.t() | nil,
          headers: [{String.t(), String.t()}]
        }

  @empty %{held: [], reserved: [], rpm: [], tpm: [], downgrade: nil, budget_id: nil, headers: []}

  @doc "An admission that holds nothing (requests that skip the checks)."
  @spec none() :: admission()
  def none, do: @empty

  # --- snapshot ---------------------------------------------------------------------------------------------------

  @doc "The compiled limits of `env_id` for the AI snapshot."
  @spec compile(String.t()) :: map()
  def compile(env_id) do
    compile_rows(
      env_id,
      Repo.all(from(b in Budget, where: b.env_id == ^env_id and b.enabled)),
      Repo.all(from(r in RateLimit, where: r.env_id == ^env_id and r.enabled)),
      Repo.all(from(v in VirtualKey, where: v.env_id == ^env_id))
    )
  end

  @doc """
  The limits from rows (`compile/1` without the database; benches and tests). Enabled budgets apply by their scope
  and are in `by_id` for the virtual keys that link one.
  """
  @spec compile_rows(String.t(), [Budget.t()], [RateLimit.t()], [VirtualKey.t()]) :: map()
  def compile_rows(env_id, budgets, rate_limits, vks) do
    budgets = budgets |> Enum.filter(& &1.enabled) |> Enum.sort_by(& &1.id)

    %{
      budgets: Enum.map(budgets, &compile_budget(env_id, &1)),
      by_id: Map.new(budgets, &{&1.id, compile_budget(env_id, &1)}),
      rate_limits:
        rate_limits
        |> Enum.filter(& &1.enabled)
        |> Enum.sort_by(& &1.id)
        |> Enum.map(&compile_rate(env_id, &1)),
      vks: Map.new(vks, &{&1.key_id, compile_vk(env_id, &1)})
    }
  end

  @doc "The limits of an environment without rows."
  @spec empty_limits() :: map()
  def empty_limits, do: %{budgets: [], by_id: %{}, rate_limits: [], vks: %{}}

  defp compile_budget(env_id, b),
    do: %{
      id: b.id,
      name: b.name,
      scope: b.scope,
      scope_id: user_ref(env_id, b.scope, b.scope_id),
      unit: b.period,
      cost: b.limit_cost_micros,
      tokens: b.limit_tokens,
      action: Budget.action(b.action),
      strict: b.mode == :strict,
      thresholds: b.alert_thresholds
    }

  defp compile_rate(env_id, r),
    do: %{
      id: r.id,
      scope: r.scope,
      scope_id: user_ref(env_id, r.scope, r.scope_id),
      rpm: r.rpm,
      tpm: r.tpm,
      concurrency: r.concurrency,
      global: r.global
    }

  defp compile_vk(env_id, v) do
    rl = v.rate_limits || %{}

    %{
      allowed: MapSet.new(v.allowed_aliases),
      raw: v.allow_raw_models,
      budget_id: v.budget_id,
      origins: v.allowed_origins,
      require_user_token: v.require_user_token,
      bound_user_id: v.bound_user_id,
      callback_hosts: v.callback_hosts,
      store_conversations: v.store_conversations,
      rate:
        if(rl == %{},
          do: nil,
          else: %{
            id: "vk",
            scope: :key,
            scope_id: v.key_id,
            rpm: rl["rpm"],
            tpm: rl["tpm"],
            concurrency: rl["concurrency"],
            global: false
          }
        ),
      env_id: env_id
    }
  end

  # user scope ids may be app user ids: compare as the derived usr_ id, like the spend counters
  defp user_ref(env_id, :user, id) when is_binary(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> id
      _ -> Ket.ID.derive_user(env_id, :app_user, id)
    end
  end

  defp user_ref(_env_id, _scope, id), do: id

  @doc "The virtual key policy of `key_id` in `snap` (a key without settings may use nothing)."
  @spec vk(Snapshot.t(), String.t()) :: map()
  def vk(snap, key_id) do
    Map.get(limits(snap).vks, key_id) ||
      %{
        allowed: MapSet.new(),
        raw: false,
        budget_id: nil,
        origins: [],
        require_user_token: false,
        bound_user_id: nil,
        callback_hosts: [],
        store_conversations: nil,
        rate: nil
      }
  end

  defp limits(snap), do: Map.get(snap, :limits) || empty_limits()

  @doc "Whether a virtual key may request `model` (04 §10.4)."
  @spec model_allowed?(map(), String.t() | nil) :: boolean()
  def model_allowed?(_vk, model) when model in [nil, ""], do: false

  def model_allowed?(vk, model),
    do: MapSet.member?(vk.allowed, model) or (vk.raw and String.contains?(model, "/"))

  @doc "Whether a virtual key may send browser requests from `origin`."
  @spec origin_allowed?(map(), String.t()) :: boolean()
  def origin_allowed?(vk, origin), do: "*" in vk.origins or origin in vk.origins

  @doc """
  Whether a virtual key may name `url` as a `callback_url` (04 §24.8): an `https` URL whose host is in the key's
  `callback_hosts` (exact, or `*.example.com` for its subdomains). The delivery still goes through `Ket.Egress`.
  """
  @spec callback_allowed?(map(), String.t()) :: boolean()
  def callback_allowed?(vk, url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" ->
        h = String.downcase(h)

        Enum.any?(vk.callback_hosts, fn
          "*." <> base -> String.ends_with?(h, "." <> base)
          host -> host == h
        end)

      _ ->
        false
    end
  end

  def callback_allowed?(_vk, _url), do: false

  # --- admission --------------------------------------------------------------------------------------------------

  @doc """
  Admits one request. `r`: `env_id`, `key_id`, `kind`, `user_id` (`usr_` or nil), `alias_id` (or nil), `model`,
  `est_tokens` (input estimate + max output), `est_cost` (micro-USD, 0 without prices), `project_id` and `tz` (the
  project timezone, `snap.env.tz`).
  """
  @spec admit(Snapshot.t(), map()) ::
          {:ok, admission()} | {:error, Error.t(), [{String.t(), String.t()}]}
  def admit(snap, r) do
    l = limits(snap)
    vk = if r.kind == :vk, do: vk(snap, r.key_id)

    if l.budgets == [] and l.rate_limits == [] and
         (vk == nil or (vk.budget_id == nil and vk.rate == nil)) do
      {:ok, @empty}
    else
      do_admit(l, vk, r)
    end
  rescue
    # no limits table (the ai role is not running here): nothing is enforced; any other error surfaces
    e in ArgumentError ->
      if :ets.whereis(@limits) == :undefined, do: {:ok, @empty}, else: reraise(e, __STACKTRACE__)
  end

  defp do_admit(l, vk, r) do
    case check_budgets(budgets_for(l, vk, r), r, nodes(), {[], nil, nil}) do
      {:error, e, rsv} ->
        unreserve(rsv)
        {:error, e, []}

      {:ok, rsv, downgrade, bid} ->
        admit_rates(l, vk, r, rsv, downgrade, bid)
    end
  end

  # the key's own limits first, and a rejection refunds what was taken: a flooding key cannot drain shared limits
  defp admit_rates(l, vk, r, rsv, downgrade, bid) do
    rates = Enum.filter(List.wrap(vk && vk.rate) ++ l.rate_limits, &rate_id(&1, r))

    case check_rates(rates, r, nodes(), %{@empty | reserved: rsv}) do
      {:ok, adm} ->
        {:ok, %{adm | downgrade: downgrade, budget_id: bid}}

      {:error, e, headers, adm} ->
        for {k, cost} <- adm.rpm ++ adm.tpm, do: adjust(k, -cost)
        release(%{adm | reserved: rsv})
        {:error, e, headers}
    end
  end

  defp nodes do
    :ets.lookup_element(@limits, :nodes, 2)
  rescue
    ArgumentError -> 1
  end

  defp budgets_for(l, vk, r) do
    linked = vk && vk.budget_id && Map.get(l.by_id, vk.budget_id)
    own = for b <- l.budgets, applies?(b, r), do: b
    if linked && linked not in own, do: [linked | own], else: own
  end

  defp applies?(%{scope: :env}, _r), do: true
  defp applies?(%{scope: :key, scope_id: id}, r), do: id in [nil, r.key_id]
  defp applies?(%{scope: :user, scope_id: id}, r), do: r.user_id != nil and id in [nil, r.user_id]

  defp applies?(%{scope: :alias, scope_id: id}, r),
    do: id != nil and id in [r[:alias_id], r[:model]]

  defp applies?(%{scope: :cohort, scope_id: coh}, r),
    do: r.user_id != nil and cohort_member?(r.env_id, r[:project_id], coh, r.user_id)

  # what a budget's window is measured on for this request
  defp measure(%{scope: :env}, _r), do: {:env, ""}
  defp measure(%{scope: :key, scope_id: id}, r), do: {:key, id || r.key_id}
  defp measure(%{scope: :user, scope_id: id}, r), do: {:user, id || r.user_id}
  defp measure(%{scope: :cohort}, r), do: {:user, r.user_id}
  defp measure(%{scope: :alias, scope_id: id}, r), do: {:alias, r[:alias_id] || id}

  defp cohort_member?(env_id, project_id, coh, user_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@limits, {:coh, env_id, coh, user_id}) do
      [{_, member, at}] ->
        if now - at > @cohort_ttl_ms,
          do: Concurrency.lookup_cohort(env_id, project_id, coh, user_id)

        member

      [] ->
        Concurrency.lookup_cohort(env_id, project_id, coh, user_id)
        false
    end
  end

  defp check_budgets([], _r, _n, {rsv, down, bid}), do: {:ok, rsv, down, bid}

  defp check_budgets([b | rest], r, n, {rsv, down, bid} = acc) do
    {scope, id} = measure(b, r)

    if id == nil do
      check_budgets(rest, r, n, acc)
    else
      {start, v} = Spend.window(r.env_id, scope, id, b.unit, r[:tz])
      {over, rsv} = over(b, v, r, n, {b.id, id, start}, rsv)

      case {over, b.action} do
        {false, _} ->
          check_budgets(rest, r, n, {rsv, down, bid})

        {true, :notify} ->
          check_budgets(rest, r, n, {rsv, down, bid})

        {true, {:downgrade, model}} when model != r.model ->
          check_budgets(rest, r, n, {rsv, down || model, bid || b.id})

        {true, {:downgrade, _model}} ->
          check_budgets(rest, r, n, {rsv, down, bid})

        {true, _} ->
          {:error,
           Error.new(
             :budget_exceeded,
             "budget #{b.name} (#{b.id}) is used up for this #{b.unit}",
             %{budget_id: b.id, period: b.unit, window_start: start}
           ), rsv}
      end
    end
  end

  defp over(%{strict: false} = b, v, _r, _n, _k, rsv),
    do: {exceeded?(b.cost, v.cost_micros) or exceeded?(b.tokens, v.tokens), rsv}

  # strict: reserve the worst case on this node's share of what is left; give it back when it does not fit
  defp over(b, v, r, n, {bid, id, start}, rsv) do
    k = {:rsv, bid, id, start}
    cost = if b.cost, do: r.est_cost, else: 0
    tok = if b.tokens, do: r.est_tokens, else: 0
    [rc, rt] = :ets.update_counter(@limits, k, [{2, cost}, {3, tok}], {k, 0, 0})

    if fits?(b.cost, v.cost_micros, rc, n) and fits?(b.tokens, v.tokens, rt, n) do
      {false, [{k, cost, tok} | rsv]}
    else
      :ets.update_counter(@limits, k, [{2, -cost}, {3, -tok}])
      {true, rsv}
    end
  end

  defp exceeded?(nil, _spent), do: false
  defp exceeded?(limit, spent), do: spent >= limit

  defp fits?(nil, _spent, _reserved, _n), do: true
  defp fits?(limit, spent, reserved, n), do: spent < limit and reserved <= div(limit - spent, n)

  defp unreserve(rsv),
    do: for({k, c, t} <- rsv, do: :ets.update_counter(@limits, k, [{2, -c}, {3, -t}], {k, 0, 0}))

  # the counter id of a rate limit for this request, nil when it does not apply
  defp rate_id(%{scope: :env}, _r), do: ""
  defp rate_id(%{scope: :key, scope_id: id}, r), do: if(id in [nil, r.key_id], do: r.key_id)

  defp rate_id(%{scope: :user, scope_id: id}, r),
    do: if(r.user_id != nil and id in [nil, r.user_id], do: r.user_id)

  defp check_rates([], _r, _n, adm),
    do: {:ok, %{adm | headers: for({k, v} <- adm.headers, do: {k, Integer.to_string(v)})}}

  defp check_rates([rl | rest], r, n, adm) do
    cid = rate_id(rl, r)

    with {:ok, adm} <- take(rl, :rpm, rl.rpm, 1, cid, r, n, adm),
         {:ok, adm} <- take(rl, :tpm, rl.tpm, r.est_tokens, cid, r, n, adm),
         {:ok, adm} <- hold(rl, cid, r, n, adm) do
      check_rates(rest, r, n, adm)
    end
  end

  defp take(_rl, _kind, nil, _cost, _cid, _r, _n, adm), do: {:ok, adm}

  defp take(%{global: true} = rl, kind, limit, cost, cid, r, n, adm) do
    gk = "ket:ai:#{kind}:#{r.env_id}:#{rl.id}:#{cid}"
    # a lone request larger than the whole limit passes an empty window, like the local buckets
    cost = min(cost, limit)

    if Global.enabled?() do
      case Global.take(gk, limit, cost) do
        :ok ->
          {:ok,
           Map.update!(
             headers(adm, kind, limit, nil, 60),
             kind,
             &[{{:global, gk, limit}, cost} | &1]
           )}

        {:limited, ms} ->
          limited(kind, limit, div(ms + 999, 1000), adm)

        :unavailable ->
          take(%{rl | global: false}, kind, limit, cost, cid, r, n, adm)
      end
    else
      take(%{rl | global: false}, kind, limit, cost, cid, r, n, adm)
    end
  end

  # rolling minute: the previous minute's count weighted by how much of it is still inside the last 60 s
  defp take(rl, kind, limit, cost, cid, r, n, adm) do
    now = System.os_time(:millisecond)
    minute = div(now, 60_000) * 60
    left_ms = 60_000 - rem(now, 60_000)
    k = {:rate, kind, r.env_id, rl.id, cid, minute}
    local = max(div(limit + n - 1, n), 1)

    prev =
      case :ets.lookup(@limits, {:rate, kind, r.env_id, rl.id, cid, minute - 60}) do
        [{_, p}] -> p
        [] -> 0
      end

    cur = :ets.update_counter(@limits, k, {2, cost}, {k, 0})
    used = div(prev * left_ms, 60_000) + cur

    # a lone request larger than the whole limit still passes an empty window
    if used > local and used > cost do
      :ets.update_counter(@limits, k, {2, -cost})
      limited(kind, local, div(left_ms + 999, 1000), adm)
    else
      adm = headers(adm, kind, local, max(local - used, 0), div(left_ms + 999, 1000))
      {:ok, Map.update!(adm, kind, &[{k, cost} | &1])}
    end
  end

  defp hold(%{concurrency: nil}, _cid, _r, _n, adm), do: {:ok, adm}

  defp hold(rl, cid, r, n, adm) do
    ck = {:conc, r.env_id, rl.id, cid}
    local = max(div(rl.concurrency + n - 1, n), 1)

    if :ets.update_counter(@limits, ck, {2, 1}, {ck, 0}) > local do
      :ets.update_counter(@limits, ck, {2, -1})
      limited(:concurrency, local, 1, adm)
    else
      :ets.insert(@inflight, {self(), ck})
      Concurrency.watch(self())
      {:ok, %{adm | held: [ck | adm.held]}}
    end
  end

  defp limited(kind, limit, retry_s, adm) do
    retry = Integer.to_string(max(retry_s, 1))

    {:error,
     Error.new(:rate_limited, "rate limit exceeded (#{kind} #{limit})", %{
       limit: kind,
       retry_after_s: max(retry_s, 1)
     }),
     [
       {"retry-after", retry},
       {"ratelimit-limit", Integer.to_string(limit)},
       {"ratelimit-remaining", "0"},
       {"ratelimit-reset", retry}
     ], adm}
  end

  # the IETF headers show the limit with the least left
  defp headers(%{headers: [_, {_, rem}, _]} = adm, _kind, _limit, remaining, _reset)
       when remaining == nil or remaining >= rem,
       do: adm

  defp headers(adm, _kind, _limit, nil, _reset), do: adm

  defp headers(adm, _kind, limit, remaining, reset),
    do: %{
      adm
      | headers: [
          {"ratelimit-limit", limit},
          {"ratelimit-remaining", remaining},
          {"ratelimit-reset", reset}
        ]
    }

  @doc "Corrects the tpm buckets from the admission estimate to `tokens` (the real usage). Once per admission."
  @spec settle(admission(), non_neg_integer()) :: admission()
  def settle(%{tpm: tpm} = adm, tokens) do
    for {k, est} <- tpm, do: adjust(k, tokens - est)
    %{adm | tpm: []}
  rescue
    ArgumentError -> adm
  end

  defp adjust({:global, gk, limit}, delta), do: Global.adjust(gk, limit, delta)
  defp adjust(k, delta), do: :ets.update_counter(@limits, k, {2, delta}, {k, 0})

  @doc "Frees the admission's concurrency slots and strict reservations (call in an `after`)."
  @spec release(admission()) :: :ok
  def release(adm) do
    for ck <- adm.held, do: Concurrency.free(self(), ck)
    unreserve(adm.reserved)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # --- alerts -----------------------------------------------------------------------------------------------------

  @doc """
  After a request was counted: every applicable budget with a threshold now crossed in its current window sends
  `ai.budget.threshold` (webhooks, once per budget, measured id, window and threshold on this node, deduplicated
  across nodes by the job) and telemetry `[:ket, :ai, :budget, :threshold]`. `r` as `admit/2` (`kind`, `key_id`,
  `user_id`, `alias_id`, `model`).
  """
  @spec after_request(Snapshot.t(), map()) :: :ok
  def after_request(snap, r) do
    l = limits(snap)
    vk = if r.kind == :vk, do: vk(snap, r.key_id)

    for b <- budgets_for(l, vk, r), b.thresholds != [], {scope, id} = measure(b, r), id != nil do
      {start, v} = Spend.window(r.env_id, scope, id, b.unit, snap.env.tz)
      pct = max(pct(v.cost_micros, b.cost), pct(v.tokens, b.tokens))
      # marks and the per-window count live until the window ends (the sweep drops them then)
      wend = Window.next(b.unit, start, snap.env.tz)
      n = {:alertn, b.id, start}

      for t <- b.thresholds,
          t <= pct,
          alerts_left?(n),
          mark = {:alert, b.id, id, start, t},
          :ets.insert_new(@limits, {mark, wend}) do
        :ets.update_counter(@limits, n, {2, 1}, {n, 0, wend})

        try do
          alert(snap, r.env_id, b, scope, id, start, t, v)
        rescue
          # not queued (no Oban here, database down): the next request retries it
          e ->
            :ets.delete(@limits, mark)
            :ets.update_counter(@limits, n, {2, -1})
            Logger.warning("AI budget alert #{b.id} #{t} % not queued: #{Exception.message(e)}")
        end
      end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp alerts_left?(n) do
    case :ets.lookup(@limits, n) do
      [{_, count, _}] -> count < @alert_cap
      [] -> true
    end
  end

  defp pct(_spent, nil), do: 0
  defp pct(spent, limit), do: div(spent * 100, limit)

  defp alert(snap, env_id, b, scope, id, start, t, v) do
    tz = snap.env.tz

    object = %{
      budget_id: b.id,
      name: b.name,
      scope: b.scope,
      scope_id: b.scope_id,
      measured: %{scope: scope, id: if(id == "", do: nil, else: id)},
      period: b.unit,
      window_start: DateTime.from_unix!(start),
      window_end: DateTime.from_unix!(Window.next(b.unit, start, tz)),
      threshold: t,
      spent_cost_micros: v.cost_micros,
      spent_tokens: v.tokens,
      limit_cost_micros: b.cost,
      limit_tokens: b.tokens,
      action: action_name(b.action)
    }

    :telemetry.execute([:ket, :ai, :budget, :threshold], %{threshold: t}, %{
      env_id: env_id,
      budget_id: b.id
    })

    Ket.Webhooks.enqueue("ai.budget.threshold", env_id, @system, object,
      dedupe: "#{b.id}:#{id}:#{start}:#{t}"
    )
  end

  defp action_name(:block), do: "block"
  defp action_name(:notify), do: "notify"
  defp action_name({:downgrade, m}), do: "downgrade:" <> m

  # --- rows -------------------------------------------------------------------------------------------------------

  @doc "A page of `env_id`'s budgets (`limit`/`after`, by id)."
  @spec list_budgets(String.t(), keyword()) :: {:ok, Ket.Repo.Page.page()} | {:error, Error.t()}
  def list_budgets(env_id, opts),
    do:
      Repo.Page.query(
        from(b in Budget, where: b.env_id == ^env_id),
        [asc: :id],
        opts[:limit],
        opts[:after]
      )

  @doc "One budget of `env_id`."
  @spec get_budget(String.t(), String.t()) :: {:ok, Budget.t()} | {:error, Error.t()}
  def get_budget(env_id, id), do: get(Budget, "bdg", env_id, id, "budget")

  @doc "Creates a budget in `env_id`."
  @spec create_budget(String.t(), map()) :: {:ok, Budget.t()} | {:error, Error.t()}
  def create_budget(env_id, attrs) do
    %Budget{env_id: env_id}
    |> Budget.changeset(attrs)
    |> Repo.insert()
    |> changed(env_id)
  end

  @doc "Updates a budget; returns `{new, old}`."
  @spec update_budget(String.t(), String.t(), map()) ::
          {:ok, {Budget.t(), Budget.t()}} | {:error, Error.t()}
  def update_budget(env_id, id, attrs) do
    with {:ok, old} <- get_budget(env_id, id),
         {:ok, new} <- old |> Budget.changeset(attrs) |> Repo.update() |> changed(env_id),
         do: {:ok, {new, old}}
  end

  @doc "Deletes a budget (virtual keys linked to it lose the link)."
  @spec delete_budget(String.t(), String.t()) :: {:ok, Budget.t()} | {:error, Error.t()}
  def delete_budget(env_id, id) do
    with {:ok, b} <- get_budget(env_id, id) do
      Repo.transact_write(fn ->
        from(v in VirtualKey, where: v.budget_id == ^b.id)
        |> Repo.update_all(set: [budget_id: nil])

        Repo.delete(b)
      end)
      |> changed(env_id)
    end
  end

  @doc """
  The live state of a budget: `%{window_start, window_end, spent}` with `spent` the counter it measures (nil when the
  budget measures each key or user on its own, or a cohort).
  """
  @spec status(Budget.t(), String.t()) :: map()
  def status(%Budget{} = b, tz) do
    now = System.os_time(:second)
    start = Window.start(b.period, now, tz)

    spent =
      case {b.scope, b.scope_id} do
        {:env, _} -> {:env, nil}
        {s, id} when s in [:key, :user, :alias] and id != nil -> {s, user_ref(b.env_id, s, id)}
        _ -> nil
      end

    %{
      window_start: start,
      window_end: Window.next(b.period, start, tz),
      spent:
        spent &&
          Map.fetch!(
            Spend.current(b.env_id, elem(spent, 0), elem(spent, 1), wait: true),
            b.period
          )
    }
  end

  @doc "A page of `env_id`'s rate limits."
  @spec list_rate_limits(String.t(), keyword()) ::
          {:ok, Ket.Repo.Page.page()} | {:error, Error.t()}
  def list_rate_limits(env_id, opts),
    do:
      Repo.Page.query(
        from(r in RateLimit, where: r.env_id == ^env_id),
        [asc: :id],
        opts[:limit],
        opts[:after]
      )

  @doc "One rate limit of `env_id`."
  @spec get_rate_limit(String.t(), String.t()) :: {:ok, RateLimit.t()} | {:error, Error.t()}
  def get_rate_limit(env_id, id), do: get(RateLimit, "rtl", env_id, id, "rate limit")

  @doc "Creates a rate limit in `env_id`."
  @spec create_rate_limit(String.t(), map()) :: {:ok, RateLimit.t()} | {:error, Error.t()}
  def create_rate_limit(env_id, attrs) do
    %RateLimit{env_id: env_id}
    |> RateLimit.changeset(attrs)
    |> Repo.insert()
    |> changed(env_id)
  end

  @doc "Updates a rate limit; returns `{new, old}`."
  @spec update_rate_limit(String.t(), String.t(), map()) ::
          {:ok, {RateLimit.t(), RateLimit.t()}} | {:error, Error.t()}
  def update_rate_limit(env_id, id, attrs) do
    with {:ok, old} <- get_rate_limit(env_id, id),
         {:ok, new} <- old |> RateLimit.changeset(attrs) |> Repo.update() |> changed(env_id),
         do: {:ok, {new, old}}
  end

  @doc "Deletes a rate limit."
  @spec delete_rate_limit(String.t(), String.t()) :: {:ok, RateLimit.t()} | {:error, Error.t()}
  def delete_rate_limit(env_id, id) do
    with {:ok, r} <- get_rate_limit(env_id, id), do: r |> Repo.delete() |> changed(env_id)
  end

  # --- virtual keys -----------------------------------------------------------------------------------------------

  @doc """
  Issues a `ket_vk_` key for `env` (`org_id` of its project) with AI settings. `attrs`: `name`, `expires_at` and the
  `Ket.AI.VirtualKey` fields. Returns the plaintext (shown once), the key and its settings.
  """
  @spec create_virtual_key(map(), String.t(), map(), String.t() | nil) ::
          {:ok, String.t(), struct(), VirtualKey.t()} | {:error, Error.t()}
  def create_virtual_key(env, org_id, attrs, created_by) do
    attrs = Map.put_new(attrs, :require_user_token, (attrs[:allowed_origins] || []) != [])
    cs = VirtualKey.changeset(%VirtualKey{env_id: env.id}, attrs)

    with :ok <- valid(cs),
         :ok <- budget_in_env(env.id, Ecto.Changeset.get_field(cs, :budget_id)),
         {:ok, token, key} <-
           issue(%{
             kind: :vk,
             org_id: org_id,
             env_id: env.id,
             name: attrs[:name],
             expires_at: attrs[:expires_at],
             created_by: created_by
           }) do
      case cs
           |> Ecto.Changeset.put_change(:key_id, key.id)
           |> Ecto.Changeset.put_change(:updated_at, DateTime.utc_now())
           |> Repo.insert() do
        {:ok, vk} ->
          flush(env.id)
          {:ok, token, key, vk}

        {:error, cs} ->
          Ket.Keys.revoke(key.id)
          {:error, Error.from_changeset(cs)}
      end
    end
  end

  defp issue(attrs) do
    case Ket.Keys.issue(attrs) do
      {:ok, token, key} -> {:ok, token, key}
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
      {:error, _} -> {:error, Error.new(:not_found, "environment not found")}
    end
  end

  defp valid(cs), do: if(cs.valid?, do: :ok, else: {:error, Error.from_changeset(cs)})

  defp budget_in_env(_env_id, nil), do: :ok

  defp budget_in_env(env_id, id) do
    case get_budget(env_id, id) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "budget_id is no budget of this environment")}
    end
  end

  @doc "A virtual key of `env_id` with its settings: `{key, settings}`."
  @spec get_virtual_key(String.t(), String.t()) ::
          {:ok, {struct(), VirtualKey.t()}} | {:error, Error.t()}
  def get_virtual_key(env_id, key_id) do
    with {:ok, _} <- Ket.ID.decode(key_id, "key"),
         %VirtualKey{} = vk <- Repo.get_by(VirtualKey, key_id: key_id, env_id: env_id),
         %{} = key <- Repo.get(Ket.Keys.Key, key_id) do
      {:ok, {key, vk}}
    else
      _ -> {:error, Error.new(:not_found, "virtual key not found")}
    end
  end

  @doc """
  A page of `env_id`'s virtual keys (revoked ones too) as `{key, settings}`, and the count of matches;
  `opts[:q]` searches the key's name and display prefix, `revoked: true | false` keeps only revoked or live keys.
  """
  @spec list_virtual_keys(String.t(), keyword()) ::
          {:ok, {list(), String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def list_virtual_keys(env_id, opts) do
    q = from(v in VirtualKey, where: v.env_id == ^env_id)

    keys =
      Ket.Keys.Key
      |> Repo.Page.search([:name, :display_prefix], opts[:q])
      |> revoked(opts[:revoked])

    q =
      if opts[:q] in [nil, ""] and opts[:revoked] == nil,
        do: q,
        else: from(v in q, where: v.key_id in subquery(select(keys, [k], k.id)))

    with {:ok, {rows, next, total}} <-
           Repo.Page.counted(q, [asc: :key_id], opts[:limit], opts[:after]) do
      ids = Enum.map(rows, & &1.key_id)
      keys = from(k in Ket.Keys.Key, where: k.id in ^ids) |> Repo.all() |> Map.new(&{&1.id, &1})
      {:ok, {for(v <- rows, k = keys[v.key_id], do: {k, v}), next, total}}
    end
  end

  defp revoked(q, true), do: from(k in q, where: not is_nil(k.revoked_at))
  defp revoked(q, false), do: from(k in q, where: is_nil(k.revoked_at))
  defp revoked(q, nil), do: q

  @doc "Changes a virtual key's settings (and `name`); returns `{key, new, old}`."
  @spec update_virtual_key(String.t(), String.t(), map()) ::
          {:ok, {struct(), VirtualKey.t(), VirtualKey.t()}} | {:error, Error.t()}
  def update_virtual_key(env_id, key_id, attrs) do
    with {:ok, {key, old}} <- get_virtual_key(env_id, key_id),
         cs = VirtualKey.changeset(old, redefault(old, attrs)),
         :ok <- valid(cs),
         :ok <- budget_in_env(env_id, Ecto.Changeset.get_field(cs, :budget_id)) do
      Repo.transact_write(fn -> write_virtual_key(env_id, key, cs, old, attrs[:name]) end)
    end
  end

  defp write_virtual_key(env_id, key, cs, old, name) do
    with {:ok, key} <- rename(key, name),
         {:ok, new} <-
           cs
           |> Ecto.Changeset.put_change(:updated_at, DateTime.utc_now())
           |> Repo.update()
           |> changed(env_id),
         do: {:ok, {key, new, old}}
  end

  # a key made browser-capable by an update gets the create default (user token required) unless it is sent
  defp redefault(%{allowed_origins: []}, %{allowed_origins: [_ | _]} = attrs),
    do: Map.put_new(attrs, :require_user_token, true)

  defp redefault(_old, attrs), do: attrs

  defp rename(key, nil), do: {:ok, key}

  defp rename(key, name) do
    key
    |> Ecto.Changeset.change(name: name)
    |> Ecto.Changeset.validate_length(:name, min: 1, max: 200)
    |> Repo.update()
    |> case do
      {:ok, k} -> {:ok, k}
      {:error, cs} -> {:error, Error.from_changeset(cs)}
    end
  end

  @doc "Revokes a virtual key on every node (its settings stay for the audit trail)."
  @spec revoke_virtual_key(String.t(), String.t()) ::
          {:ok, {struct(), VirtualKey.t()}} | {:error, Error.t()}
  def revoke_virtual_key(env_id, key_id) do
    with {:ok, {key, vk}} <- get_virtual_key(env_id, key_id) do
      _ = Ket.Keys.revoke(key.id)
      flush(env_id)
      {:ok, {Repo.get(Ket.Keys.Key, key.id), vk}}
    end
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  defp get(schema, prefix, env_id, id, what) do
    with {:ok, _} <- Ket.ID.decode(id, prefix),
         %{} = row <- Repo.get_by(schema, id: id, env_id: env_id) do
      {:ok, row}
    else
      _ -> {:error, Error.new(:not_found, "#{what} not found")}
    end
  end

  defp changed({:ok, row}, env_id) do
    flush(env_id)
    {:ok, row}
  end

  defp changed({:error, %Ecto.Changeset{} = cs}, _env_id), do: {:error, Error.from_changeset(cs)}
  defp changed({:error, _} = e, _env_id), do: e

  defp flush(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)

  @doc """
  Tokens a request may use at most: the input estimate plus its output cap (`max_tokens` and kin, else 4096),
  clamped to 131,072 (32,768 for a virtual key `kind: :vk`, an untrusted caller).
  """
  @spec estimate(map() | term(), non_neg_integer(), atom()) :: non_neg_integer()
  def estimate(body, est_input, kind \\ :sk)

  def estimate(body, est_input, kind) when is_map(body) do
    gen = if is_map(body["generationConfig"]), do: body["generationConfig"], else: %{}

    out =
      Enum.find_value(
        [
          body["max_completion_tokens"],
          body["max_tokens"],
          body["max_output_tokens"],
          gen["maxOutputTokens"]
        ],
        4096,
        &(is_integer(&1) and &1 > 0 and &1)
      )

    est_input + min(out, if(kind == :vk, do: @vk_max_out, else: @max_out))
  end

  def estimate(_body, est_input, _kind), do: est_input + 4096
end
