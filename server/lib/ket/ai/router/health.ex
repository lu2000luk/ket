defmodule Ket.AI.Router.Health do
  @moduledoc """
  Target health and circuit breakers (04 §7.8): ETS `:ket_ai_health` (`write_concurrency`), one row per
  `{env_id, provider_id, upstream_model}`, written by the request processes (`record/3`), read by target selection
  (`factor/2`, `ttft_ms/1`, `hit_rate/1`, `out_ratio/1`) and the attempt loop (`admit?/2`).

  * Closed → open when, in the current 60 s window, errors are over half of at least 20 requests, or after 5
    consecutive failures. Open lasts 30 s, doubling on each failed probe up to 5 min; a provider `401/403` opens it
    for 5 min at once. Once the open time is over the target is half-open: one probe per 5 s is admitted (a CAS on
    the row), a success closes the breaker, a failure opens it again.
  * A `429` throttles the target for its `retry-after` (1 s without one, 60 s at most): weight 0 until then.
  * EWMAs (α 0.2, fixed point) of TTFT, the cache-hit rate and the output/input token ratio feed the strategies of
    §7.6.
  * Cluster: an open transition is broadcast on PubSub `ai_health`; another node marks that target degraded
    (weight × 0.3) for the same time instead of opening it, so one node's network trouble does not black-hole a
    provider everywhere.

  Factors (`factor/2`): closed 1.0, degraded 0.3, half-open 0.1, open or throttled 0.

  Incidents (04 §25.4, `incidents/1`): every breaker-open period (`open`, `auth` for a rejected key) and every
  degraded period another node announced, newest first, the last 20 per target in ETS `:ket_ai_health_incidents`.
  shortcut: incidents are node-local and lost on restart; move them to a table when a status history page needs
  more than the recent ones (the 30-day uptime comes from the request rows, `Ket.AI.Observe.Read`).

  Param shapes (04 §5.3 self-heal, `param_shape/2`, `learn_param_shape/3`): what upstream 400s taught this node about
  a `{provider_id, upstream_model}`'s request params (`Ket.AI.ParamCorrections` fields), in ETS
  `:ket_ai_param_shapes`: the node-local L1 in front of the corrections saved on the provider row (lost on restart;
  `forget_param_shape/2` clears it on every node after an undo).

  As built (Milestone D, #76): one tumbling 60 s window instead of six 10 s buckets; no background `health_probe`
  (probes are the admitted live requests of a half-open target, so an idle install sends nothing upstream).
  """
  use GenServer

  @table :ket_ai_health
  @incidents :ket_ai_health_incidents
  @shapes :ket_ai_param_shapes
  @max_incidents 20
  @topic "ai_health"
  @window_ms 60_000
  @min_reqs 20
  @max_consec 5
  @open_ms 30_000
  @max_open_ms 300_000
  @auth_open_ms 300_000
  @probe_every_ms 5_000
  @throttle_default_ms 1_000
  @throttle_cap_ms 60_000
  # fixed point: 1.0 = 1000
  @fx 1000

  # row: {key, state, until, open_ms, consec, win_start, reqs, errs, r429, ttft_ms, throttle_until,
  #       degraded_until, probe_at, hit_fx, out_fx, seen}
  @state 2
  @until 3
  @open 4
  @consec 5
  @win 6
  @reqs 7
  @errs 8
  @r429 9
  @ttft 10
  @throttle 11
  @degraded 12
  @hit 14
  @out 15

  @type key :: {String.t(), String.t(), String.t()}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    :ets.new(@incidents, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@shapes, [:named_table, :public, :set, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, nil}
  end

  @impl true
  # `ms` is a duration: monotonic clocks differ between nodes
  def handle_info({:ai_health_open, from, key, ms}, s) when from != node() do
    now = now()
    row(key, now)
    :ets.update_element(@table, key, {@degraded, now + ms})
    incident(key, "degraded", ms)
    {:noreply, s}
  end

  def handle_info({:ai_param_shape_forget, provider_id, model}, s) do
    :ets.delete(@shapes, {provider_id, model})
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @doc "What this node learned about the params of `model` on provider `provider_id` (`Ket.AI.ParamCorrections`)."
  @spec param_shape(String.t(), String.t()) :: map()
  def param_shape(provider_id, model) do
    case :ets.lookup(@shapes, {provider_id, model}) do
      [{_, shape}] -> shape
      [] -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  @doc "Updates the learned param shape of `model` on `provider_id` with `fun`."
  @spec learn_param_shape(String.t(), String.t(), (map() -> map())) :: :ok
  def learn_param_shape(provider_id, model, fun) do
    :ets.insert(@shapes, {{provider_id, model}, fun.(param_shape(provider_id, model))})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forgets the learned param shape of `model` on `provider_id`, here at once and on every node."
  @spec forget_param_shape(String.t(), String.t()) :: :ok
  def forget_param_shape(provider_id, model) do
    forget_local(provider_id, model)
    Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:ai_param_shape_forget, provider_id, model})
  end

  defp forget_local(provider_id, model) do
    :ets.delete(@shapes, {provider_id, model})
  rescue
    ArgumentError -> true
  end

  @doc "The health key of a target in an environment."
  @spec key(String.t(), map()) :: key()
  def key(env_id, t), do: {env_id, t.provider.id, t.upstream_model}

  @doc """
  Records one attempt's outcome: `:ok` (opts `ttft_ms`, `hit_ratio` 0..1, `out_ratio`), `:error` (a fallback
  status or a transport failure), `:rate_limited` (opt `retry_ms`) or `:auth` (provider rejected its key).
  """
  @spec record(key(), :ok | :error | :rate_limited | :auth, keyword()) :: :ok
  def record(key, outcome, opts \\ []) do
    now = now()
    row(key, now)
    roll(key, now)
    do_record(key, outcome, opts, now)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Feeds a finished response's usage (`Ket.AI.Usage` fields) into the cache-hit and output-ratio EWMAs."
  @spec usage(key(), map() | nil) :: :ok
  def usage(_key, nil), do: :ok

  def usage(key, %{input: i, output: o, cache_read: cr}) do
    prompt = i + cr

    if prompt > 0 do
      row(key, now())
      ewma(key, @hit, cr / prompt, @fx)
      ewma(key, @out, o / prompt, @fx)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def usage(_key, _u), do: :ok

  defp do_record(key, :ok, opts, _now) do
    :ets.update_counter(@table, key, {@reqs, 1})
    :ets.update_element(@table, key, {@consec, 0})
    ewma(key, @ttft, opts[:ttft_ms], 1)
    ewma(key, @hit, opts[:hit_ratio], @fx)
    ewma(key, @out, opts[:out_ratio], @fx)

    # a success while open (a request that started before) proves nothing; the half-open probe does
    if state(key) == :half_open do
      :ets.update_element(@table, key, [{@state, :closed}, {@open, @open_ms}])
      close_incident(key)
    end
  end

  defp do_record(key, :rate_limited, opts, now) do
    :ets.update_counter(@table, key, [{@reqs, 1}, {@r429, 1}])
    ms = min(opts[:retry_ms] || @throttle_default_ms, @throttle_cap_ms)
    :ets.update_element(@table, key, {@throttle, now + ms})
  end

  defp do_record(key, :auth, _opts, now), do: open(key, now, @auth_open_ms, "auth")

  defp do_record(key, :error, _opts, now) do
    [_reqs, errs, consec] =
      :ets.update_counter(@table, key, [{@reqs, 1}, {@errs, 1}, {@consec, 1}])

    r = lookup(key)
    reqs = elem(r, @reqs - 1)

    cond do
      elem(r, @state - 1) == :open and now >= elem(r, @until - 1) ->
        # a failed half-open probe: open again for twice as long
        open(key, now, min(elem(r, @open - 1) * 2, @max_open_ms))

      elem(r, @state - 1) == :open ->
        :ok

      consec >= @max_consec or (reqs >= @min_reqs and errs * 2 > reqs) ->
        open(key, now, elem(r, @open - 1))

      true ->
        :ok
    end
  end

  defp open(key, now, ms, kind \\ "open") do
    until = now + ms
    :ets.update_element(@table, key, [{@state, :open}, {@until, until}, {@open, ms}])
    incident(key, kind, ms)
    Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:ai_health_open, node(), key, ms})
  end

  # read-modify-write: two opens of one target in the same instant may keep one of them (a log, not a counter)
  defp incident(key, kind, ms) do
    i = %{kind: kind, started_at_ms: System.os_time(:millisecond), duration_ms: ms}

    old =
      case :ets.lookup(@incidents, key) do
        [{_, l}] -> l
        [] -> []
      end

    :ets.insert(@incidents, {key, Enum.take([i | old], @max_incidents)})
  rescue
    ArgumentError -> :ok
  end

  # the probe that closes the breaker ends the open incident: its duration becomes the real one
  defp close_incident(key) do
    case :ets.lookup(@incidents, key) do
      [{_, [%{kind: k, started_at_ms: t} = i | rest]}] when k in ["open", "auth"] ->
        d = max(System.os_time(:millisecond) - t, 0)
        :ets.insert(@incidents, {key, [%{i | duration_ms: d} | rest]})

      _ ->
        :ok
    end
  end

  @doc """
  The recent incidents of `key` on this node, newest first: `[%{kind: "open" | "auth" | "degraded",
  started_at_ms, duration_ms}]` (wall-clock ms).
  """
  @spec incidents(key()) :: [map()]
  def incidents(key) do
    case :ets.lookup(@incidents, key) do
      [{_, l}] -> l
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  defp ewma(_key, _pos, nil, _scale), do: :ok

  defp ewma(key, pos, x, scale) when is_number(x) do
    x = round(x * scale)

    case elem(lookup(key), pos - 1) do
      nil -> :ets.update_element(@table, key, {pos, x})
      old -> :ets.update_element(@table, key, {pos, old + div(x - old, 5)})
    end
  end

  defp roll(key, now) do
    if now - elem(lookup(key), @win - 1) >= @window_ms,
      do: :ets.update_element(@table, key, [{@win, now}, {@reqs, 0}, {@errs, 0}, {@r429, 0}])
  end

  defp row(key, now) do
    :ets.insert_new(
      @table,
      # monotonic time can be negative: "never" is the creation time, not 0
      {key, :closed, now, @open_ms, 0, now, 0, 0, 0, nil, now, now, now - 2 * @probe_every_ms,
       nil, nil, now}
    )
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [r] -> r
      [] -> nil
    end
  end

  @doc "`:closed`, `:open` or `:half_open` (open with its time over); `:closed` for an unknown target."
  @spec state(key(), integer()) :: :closed | :open | :half_open
  def state(key, now \\ now()) do
    case safe_lookup(key) do
      {_, :open, until, _, _, _, _, _, _, _, _, _, _, _, _, _} when now < until -> :open
      {_, :open, _, _, _, _, _, _, _, _, _, _, _, _, _, _} -> :half_open
      _ -> :closed
    end
  end

  @doc "The selection factor of §7.6: health × throttle (1.0, 0.3 degraded, 0.1 half-open, 0)."
  @spec factor(key(), integer()) :: float()
  def factor(key, now \\ now()) do
    case safe_lookup(key) do
      nil ->
        1.0

      r ->
        cond do
          now < elem(r, @throttle - 1) -> 0.0
          state(key, now) == :open -> 0.0
          state(key, now) == :half_open -> 0.1
          now < elem(r, @degraded - 1) -> 0.3
          true -> 1.0
        end
    end
  end

  @doc """
  Whether an attempt may go to the target now: always unless open; a half-open target admits one probe per 5 s
  (the caller that wins the slot).
  """
  @spec admit?(key(), integer()) :: boolean()
  def admit?(key, now \\ now()) do
    case state(key, now) do
      :closed ->
        true

      :open ->
        false

      :half_open ->
        # CAS: only the caller that moves probe_at forward gets the probe
        ms = [
          {{key, :open, :"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :"$8", :"$9", :"$10",
            :"$11", :"$12", :"$13", :"$14"}, [{:<, :"$11", now - @probe_every_ms}],
           [
             {{{:const, key}, :open, :"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :"$8",
               :"$9", :"$10", now, :"$12", :"$13", :"$14"}}
           ]}
        ]

        :ets.select_replace(@table, ms) == 1
    end
  rescue
    ArgumentError -> true
  end

  @doc "EWMA TTFT in ms, nil before the first success."
  def ttft_ms(key), do: field(key, @ttft, 1)

  @doc "EWMA cache-hit rate 0..1 (nil: unknown)."
  def hit_rate(key), do: field(key, @hit, @fx)

  @doc "EWMA output/input token ratio (nil: unknown)."
  def out_ratio(key), do: field(key, @out, @fx)

  defp field(key, pos, scale) do
    case safe_lookup(key) do
      nil -> nil
      r -> with v when is_integer(v) <- elem(r, pos - 1), do: v / scale
    end
  end

  @doc "Every row of `env_id` as maps (introspection)."
  @spec list(String.t()) :: [map()]
  def list(env_id) do
    now = now()

    for {{^env_id, prv, model} = key, _, until, _, consec, _, reqs, errs, r429, ttft, throttle,
         degraded, _, _, _, _} <- :ets.tab2list(@table) do
      %{
        provider_id: prv,
        upstream_model: model,
        state: state(key, now),
        open_until_ms: if(until > now, do: until - now),
        consecutive_failures: consec,
        window_requests: reqs,
        window_errors: errs,
        window_429: r429,
        ttft_ms: ttft,
        throttled: throttle > now,
        degraded: degraded > now
      }
    end
  rescue
    ArgumentError -> []
  end

  @doc "Forgets `key` (closed, no history); every key with `:all`."
  def reset(:all) do
    try do
      :ets.delete_all_objects(@incidents)
    rescue
      ArgumentError -> :ok
    end

    :ets.delete_all_objects(@table)
  end

  def reset(key) do
    try do
      :ets.delete(@incidents, key)
    rescue
      ArgumentError -> :ok
    end

    :ets.delete(@table, key)
  end

  defp safe_lookup(key) do
    lookup(key)
  rescue
    ArgumentError -> nil
  end

  defp now, do: System.monotonic_time(:millisecond)
end
