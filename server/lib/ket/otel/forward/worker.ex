defmodule Ket.Otel.Forward.Worker do
  @moduledoc """
  The forwarder of one destination in one environment on one edge node (21 §5.2, #402): a member of the WAL consumer
  group `:otel_forward` (`Ket.Ingest.WAL.Group`), so its position in the log survives a restart and the log keeps what
  it has not delivered, up to `max_lag`.

  Every `poll_ms` (200) it reads its environment's records from the log, runs the destination's rules on the entries
  the receiver marked (`Ket.Otel.Forward.Pipeline.route/3`) and buffers what is sent per rule, signal and hop list
  (`via`: the `x-ket-forwarded` header speaks for a whole request, so items that came different ways never share
  one). A buffer goes out as one OTLP request at `max_items`, `max_bytes` or `max_delay_ms`, one request per buffer
  and at most `max_requests` per rule and signal at a time (`Ket.Otel.Export.send_now/4`: the install's own wire
  format).

    * **Retries**: 429, 502, 503, 504 and transport errors keep the batch and send it again after 1, 2, 4 … s, at most
      `max_wait_ms`, until it is delivered or passes `max_lag`. A `Retry-After` is honoured as given (at most
      `max_lag`: what waits longer is dropped anyway) and holds back every request of that signal. Meanwhile at most
      `pending_bytes` (or two of the largest batches) wait in memory; the rest stays in the log. Any other answer
      drops the batch (`rejected`).
    * **Acks**: the cursor is the oldest item not yet delivered or dropped, so delivery is at least once: after a
      crash or a rule change the batches in flight are sent again.
    * **Past `max_lag`** (`{:wal_skip, pos}` from the group) everything before `pos` that the rules would have sent
      is counted as dropped (`lag`) and the install is `degraded` for `degraded_s` (`Ket.Integrations.degrade/3`).

  Every `report_ms` (15 s) it adds its counts to `Ket.Otel.Forward.Stats`, records drops as the ingestion warning
  `otel_forward_dropped` (event = the reason, so an alert rule can watch it) and stores its health in the
  environment's own telemetry, whatever `otel.store` says: metrics `ket.forward.items{destination, outcome}`,
  `ket.forward.dropped{destination, reason}`, `ket.forward.lag{destination}` (seconds) and a log record of service
  `ket` per problem. A rule with `events` (a Ket peer, 21 §9.4) also takes the environment's analytics events from
  the log; those that already were in this environment are left out, as `x-ket-forwarded` does for telemetry.
  Telemetry: `[:ket, :otel, :forward, :sent | :dropped]` (`items`; meta `signal`, `reason`),
  `[:ket, :otel, :forward, :lag]` (`seconds`, `bytes`; meta `destination`).
  """
  use GenServer

  require Logger

  alias Ket.Ingest.{EnvConfig, Warnings}
  alias Ket.Ingest.WAL.{Group, Log}
  alias Ket.{Integrations, Otel}
  alias Ket.Otel.{Export, Forward}
  alias Ket.Otel.Forward.{Item, Pipeline, Rule, Stats}

  @defaults %{
    poll_ms: 200,
    report_ms: 15_000,
    backoff_ms: 1_000,
    max_wait_ms: 30_000,
    max_lag_ms: 900_000,
    pending_bytes: 16 * 1024 * 1024,
    read_items: 200,
    read_bytes: 4 * 1024 * 1024,
    max_requests: 4,
    degraded_s: 900
  }
  @kinds ~w(otel_span otel_log otel_metric alert)a

  @doc """
  Started by the group with `%{group, key, cursor, arg, opts}`; `arg` is `%{env_id, inst, rules}`
  (`Ket.Otel.Forward.members/0`), `opts` override the defaults: `poll_ms` (200), `report_ms` (15 s), `backoff_ms`
  (1 s), `max_wait_ms` (30 s, the longest pause without a `Retry-After`), `max_lag_ms` (15 min), `pending_bytes`
  (16 MiB), `read_items` (200) and `read_bytes` (4 MiB) per read, `max_requests` (4), `degraded_s` (900).
  """
  def start_link(member), do: GenServer.start_link(__MODULE__, member)

  @doc "Stores the counts now (tests)."
  @spec report(pid()) :: :ok
  def report(pid), do: GenServer.call(pid, :report, 30_000)

  @impl true
  def init(m) do
    # the counts are stored on the way out
    Process.flag(:trap_exit, true)
    {:ok, tasks} = Task.Supervisor.start_link()

    st = %{
      group: m.group,
      key: m.key,
      opts: m.opts,
      tasks: tasks,
      arg: nil,
      rules: [],
      events?: false,
      route: %{},
      next: m.cursor,
      skip: nil,
      bufs: %{},
      # task ref => buffer key
      flying: %{},
      # signal => when its destination's Retry-After ends
      hold: %{},
      counts: %{},
      problems: %{},
      lag: %{bytes: 0, ms: 0}
    }

    Process.send_after(self(), :report, opt(st, :report_ms))
    {:ok, m.arg |> configure(st) |> schedule()}
  end

  defp opt(st, key), do: Keyword.get(st.opts, key) || @defaults[key]

  defp schedule(st) do
    Process.send_after(self(), :poll, opt(st, :poll_ms))
    st
  end

  # new settings of the install apply to what waits; new rules read it again from the log
  defp configure(arg, st) do
    policy = EnvConfig.get(arg.env_id).pii_policy
    {:ok, {_, destination}} = Ket.ID.decode(arg.inst.id)

    st =
      if st.arg == nil or st.arg.rules == arg.rules,
        do: st,
        else: %{st | next: position(st), bufs: %{}, flying: %{}}

    st = if st.arg == nil or st.arg.inst == arg.inst, do: st, else: retry_now(st)

    %{
      st
      | arg: arg,
        rules: Enum.map(arg.rules, &Rule.compile/1),
        events?: Enum.any?(arg.rules, &("events" in &1.signals)),
        route: %{policy: policy, destination: destination}
    }
  end

  # the install may be fixed: a long pause for the old one ends
  defp retry_now(st) do
    for {key, %{batch: %{ref: nil, wait: wait}}} <- st.bufs, do: send(self(), {:retry, key, wait})
    %{st | hold: %{}}
  end

  @impl true
  def handle_call(:report, _from, st), do: {:reply, :ok, store(st)}

  @impl true
  def handle_info(:poll, st), do: {:noreply, st |> work() |> schedule()}
  def handle_info(:more, st), do: {:noreply, work(st)}

  def handle_info(:report, st) do
    Process.send_after(self(), :report, opt(st, :report_ms))
    {:noreply, store(st)}
  end

  # `wait` names the pause: the timer of a batch that is gone must not send another one early
  def handle_info({:retry, key, wait}, st) do
    case st.bufs do
      %{^key => %{signal: signal, batch: %{ref: nil, wait: ^wait} = batch} = buf} ->
        case held(st, signal) do
          0 ->
            {:noreply, send_batch(st, key)}

          ms ->
            batch = %{batch | wait: retry_in(key, ms)}
            {:noreply, %{st | bufs: Map.put(st.bufs, key, %{buf | batch: batch})}}
        end

      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:wal_member, arg}, st), do: {:noreply, configure(arg, st)}

  def handle_info({:wal_lag, lag}, st) do
    :telemetry.execute(
      [:ket, :otel, :forward, :lag],
      %{bytes: lag.bytes, seconds: lag.ms / 1000},
      %{
        destination: st.arg.inst.name
      }
    )

    {:noreply, %{st | lag: lag}}
  end

  def handle_info({:wal_skip, pos}, st), do: {:noreply, %{st | skip: pos} |> give_up() |> work()}

  def handle_info({ref, result}, %{flying: f} = st) when is_map_key(f, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, st |> answered(ref, result) |> work()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{flying: f} = st)
      when is_map_key(f, ref),
      do: {:noreply, st |> answered(ref, {:crash, "the batch could not be sent"}) |> work()}

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, st), do: store(st)

  # --- reading ------------------------------------------------------------------------------------------------------

  defp work(st) do
    st = st |> read() |> flush()
    Group.ack(st.group, st.key, position(st))
    st
  end

  defp read(st) do
    head = Log.head()

    if head != nil and st.next < head and room?(st),
      do: read(truncated(st), head),
      else: st
  end

  defp read(st, head) do
    case Log.read_range(st.next, head, opt(st, :read_items), opt(st, :read_bytes), st.arg.env_id) do
      {:ok, records, cursor} ->
        if cursor != :eof, do: send(self(), :more)
        st = Enum.reduce(records, st, &record/2)
        %{st | next: if(cursor == :eof, do: head, else: cursor)}

      {:error, reason} ->
        problem(st, nil, "the write-ahead log is unreadable: #{inspect(reason)}")
    end
  end

  # the log stopped waiting for this forwarder (its cap): what it deleted cannot be counted
  defp truncated(st) do
    oldest = Log.oldest()

    if oldest != nil and st.next < oldest,
      do: problem(%{st | next: oldest}, nil, "the write-ahead log dropped unread telemetry"),
      else: st
  end

  defp room?(st) do
    limit =
      st.rules
      |> Enum.map(&(2 * &1.batch["max_bytes"]))
      |> Enum.max(fn -> 0 end)
      |> max(opt(st, :pending_bytes))

    st.bufs |> Map.values() |> Enum.map(&pending_bytes/1) |> Enum.sum() < limit
  end

  defp pending_bytes(%{bytes: n, batch: nil}), do: n
  defp pending_bytes(%{bytes: n, batch: b}), do: n + b.bytes

  defp record({pos, env_id, events}, %{arg: %{env_id: env_id}} = st) do
    Enum.reduce(events, st, fn e, st ->
      case marked(e, st) do
        nil -> st
        entry -> item(st, pos, entry)
      end
    end)
  end

  defp record(_other_env, st), do: st

  defp marked({:otel_forward, entry}, st), do: marked(entry, st)
  defp marked({kind, %{fwd: %{}}} = entry, _st) when kind in @kinds, do: entry

  defp marked({ev, %{}} = wal, %{events?: true} = st) when is_tuple(ev) do
    {:event, c} = entry = Item.event(wal)
    if Forward.loop?(c.fwd.via, st.arg.env_id), do: nil, else: entry
  end

  defp marked(_, _st), do: nil

  # an item that breaks a rule must not stop the ones behind it
  defp item(st, pos, entry) do
    case Pipeline.route(entry, st.rules, st.route) do
      {:unmatched, _} -> st
      {:sampled_out, rule, _} -> count(st, rule.id, "sampled_out", 1)
      {:send, rule, item} -> buffer(st, pos, rule, item)
    end
  rescue
    e -> problem(st, nil, "an item was skipped: #{Exception.message(e)}")
  end

  defp buffer(%{skip: skip} = st, pos, rule, item) when skip != nil and pos < skip,
    do: dropped(st, rule, item.signal, 1, "lag")

  defp buffer(st, pos, rule, item) do
    key = {rule.id, item.signal, item.via}
    size = Item.size(item)

    buf =
      Map.get(st.bufs, key) ||
        %{
          rule: rule,
          signal: item.signal,
          items: :queue.new(),
          n: 0,
          bytes: 0,
          since: now(),
          batch: nil
        }

    buf = %{
      buf
      | items: :queue.in({pos, size, item}, buf.items),
        n: buf.n + 1,
        bytes: buf.bytes + size,
        since: if(buf.n == 0, do: now(), else: buf.since)
    }

    %{st | bufs: Map.put(st.bufs, key, buf)}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # the oldest item that is not done, else the read position
  defp position(st) do
    st.bufs
    |> Enum.flat_map(fn {_, buf} ->
      waiting = if buf.n > 0, do: [first(buf)], else: []
      if buf.batch, do: [buf.batch.items |> hd() |> elem(0) | waiting], else: waiting
    end)
    |> Enum.min(fn -> st.next end)
  end

  # --- batches ------------------------------------------------------------------------------------------------------

  # the oldest first: many hop lists share the requests of their rule and signal
  defp flush(st) do
    for({key, %{batch: nil, n: n} = buf} when n > 0 <- st.bufs, do: {first(buf), key})
    |> Enum.sort()
    |> Enum.reduce(st, fn {_, key}, st -> flush(st, key, st.bufs[key]) end)
  end

  defp flush(st, key, %{n: n, rule: %{batch: b}} = buf) do
    due? =
      n >= b["max_items"] or buf.bytes >= b["max_bytes"] or
        now() - buf.since >= b["max_delay_ms"]

    if due? and held(st, buf.signal) == 0 and slot?(st, key) do
      {items, bytes, buf} = take(buf, b, [], 0, 0)
      batch = %{items: items, bytes: bytes, attempt: 0, ref: nil, wait: nil}
      send_batch(%{st | bufs: Map.put(st.bufs, key, %{buf | batch: batch, since: now()})}, key)
    else
      st
    end
  end

  defp first(buf), do: buf.items |> :queue.get() |> elem(0)

  # a batch that waits for its retry keeps its slot
  defp slot?(st, {rule_id, signal, _via}) do
    busy = for {{^rule_id, ^signal, _}, %{batch: %{}}} <- st.bufs, do: 1
    length(busy) < opt(st, :max_requests)
  end

  # how long the signal still has to wait
  defp held(st, signal), do: max(Map.get(st.hold, signal, now()) - now(), 0)

  # the oldest items, at least one, within the rule's bounds
  defp take(buf, b, items, n, bytes) do
    with true <- buf.n > 0 and n < b["max_items"],
         {:value, {_, size, _} = i} <- :queue.peek(buf.items),
         true <- n == 0 or bytes + size <= b["max_bytes"] do
      buf = %{buf | items: :queue.drop(buf.items), n: buf.n - 1, bytes: buf.bytes - size}
      take(buf, b, [i | items], n + 1, bytes + size)
    else
      _ -> {Enum.reverse(items), bytes, buf}
    end
  end

  defp send_batch(st, {_rule_id, _signal, via} = key) do
    %{batch: batch, rule: rule, signal: signal} = buf = st.bufs[key]
    items = Enum.map(batch.items, &elem(&1, 2))
    inst = compression(st.arg.inst, rule.batch["compression"])
    env_id = st.arg.env_id

    task =
      Task.Supervisor.async_nolink(st.tasks, fn ->
        sent = items |> Pipeline.aggregate(rule) |> Enum.map(&elem(&1, 0))

        Export.send_now(
          inst,
          signal,
          Item.request(signal, sent),
          Forward.headers(via, env_id)
        )
      end)

    batch = %{batch | ref: task.ref, attempt: batch.attempt + 1}

    %{
      st
      | bufs: Map.put(st.bufs, key, %{buf | batch: batch}),
        flying: Map.put(st.flying, task.ref, key)
    }
  end

  defp compression(inst, nil), do: inst
  defp compression(inst, c), do: %{inst | config: Map.put(inst.config || %{}, "compression", c)}

  defp answered(st, ref, result) do
    {key, flying} = Map.pop!(st.flying, ref)
    %{batch: batch, rule: rule, signal: signal} = buf = st.bufs[key]
    st = %{st | flying: flying}
    n = length(batch.items)

    case result do
      :ok ->
        :telemetry.execute([:ket, :otel, :forward, :sent], %{items: n}, %{signal: signal})
        st |> done(key, buf) |> count(rule.id, "sent", n)

      {:retry, after_ms} ->
        ms = pause(st, after_ms, batch.attempt)
        hold = if after_ms, do: Map.put(st.hold, signal, now() + ms), else: st.hold
        batch = %{batch | ref: nil, wait: retry_in(key, ms)}

        %{st | hold: hold, bufs: Map.put(st.bufs, key, %{buf | batch: batch})}
        |> problem(rule.id, "the destination is unavailable, retrying")
        |> give_up()

      {:crash, msg} ->
        st |> done(key, buf) |> dropped(rule, signal, n, "error") |> problem(rule.id, msg)

      :skip ->
        st
        |> done(key, buf)
        |> dropped(rule, signal, n, "rejected")
        |> problem(rule.id, "the destination does not take #{signal}")

      {:error, msg} ->
        st
        |> done(key, buf)
        |> dropped(rule, signal, n, "rejected")
        |> problem(rule.id, "the destination refused a batch: #{msg}")
    end
  end

  # the vendor's own Retry-After, else a growing pause
  defp pause(st, nil, attempt) do
    ms = opt(st, :backoff_ms) * Integer.pow(2, min(attempt - 1, 10))
    min(ms, opt(st, :max_wait_ms))
  end

  defp pause(st, after_ms, _attempt),
    do: after_ms |> max(opt(st, :backoff_ms)) |> min(opt(st, :max_lag_ms))

  defp retry_in(key, ms) do
    wait = make_ref()
    Process.send_after(self(), {:retry, key, wait}, ms)
    wait
  end

  defp done(st, key, %{n: 0}), do: %{st | bufs: Map.delete(st.bufs, key)}
  defp done(st, key, buf), do: %{st | bufs: Map.put(st.bufs, key, %{buf | batch: nil})}

  # --- past max_lag -------------------------------------------------------------------------------------------------

  # what waits from before the skip position is lost; a request in flight may still deliver its batch
  defp give_up(%{skip: nil} = st), do: st

  defp give_up(st) do
    Enum.reduce(st.bufs, st, fn {key, buf}, st ->
      {old, young} = buf.items |> :queue.to_list() |> Enum.split_with(&(elem(&1, 0) < st.skip))
      {lost, batch} = give_up_batch(buf.batch, st.skip)

      buf = %{
        buf
        | items: :queue.from_list(young),
          n: length(young),
          bytes: young |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
          batch: batch
      }

      st = dropped(st, buf.rule, buf.signal, length(old) + lost, "lag")

      if buf.n == 0 and batch == nil,
        do: %{st | bufs: Map.delete(st.bufs, key)},
        else: %{st | bufs: Map.put(st.bufs, key, buf)}
    end)
  end

  defp give_up_batch(%{ref: nil, items: items} = batch, skip) do
    {old, young} = Enum.split_with(items, &(elem(&1, 0) < skip))
    bytes = young |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    {length(old), if(young != [], do: %{batch | items: young, bytes: bytes})}
  end

  defp give_up_batch(batch, _skip), do: {0, batch}

  # --- counts and health --------------------------------------------------------------------------------------------

  defp count(st, _rule_id, _outcome, 0), do: st

  defp count(st, rule_id, outcome, n),
    do: %{st | counts: Map.update(st.counts, {rule_id, outcome}, n, &(&1 + n))}

  defp dropped(st, _rule, _signal, 0, _reason), do: st

  defp dropped(st, rule, signal, n, reason) do
    :telemetry.execute([:ket, :otel, :forward, :dropped], %{items: n}, %{
      signal: signal,
      reason: reason
    })

    count(st, rule.id, "dropped." <> reason, n)
  end

  # one per rule (nil: the forwarder) and report, the newest
  defp problem(st, rule_id, msg), do: %{st | problems: Map.put(st.problems, rule_id, msg)}

  # the app DB being away must not stop the deliveries: the counts then stay for the next report
  defp store(%{counts: c, problems: p, lag: %{bytes: 0}} = st) when c == %{} and p == %{}, do: st

  defp store(st) do
    saved =
      guarded(st, fn ->
        Stats.add(st.counts)
        Forward.record_errors(st.problems)
      end)

    if saved == :ok do
      guarded(st, fn -> announce(st) end)
      %{st | counts: %{}, problems: %{}}
    else
      st
    end
  end

  defp guarded(st, fun) do
    fun.()
    :ok
  rescue
    e ->
      Logger.warning(
        "OTel forwarding to #{st.arg.inst.name}: health not stored: #{Exception.message(e)}"
      )

      :error
  end

  defp announce(%{arg: %{env_id: env_id, inst: inst}} = st) do
    lost = sum(st.counts, "dropped.lag")

    if lost > 0 do
      until = DateTime.add(DateTime.utc_now(), opt(st, :degraded_s), :second)
      Integrations.degrade(inst.id, "forwarding fell behind: #{lost} items were dropped", until)
    end

    for r <- Stats.reasons(), n = sum(st.counts, "dropped." <> r), n > 0 do
      Warnings.record(env_id, "otel_forward_dropped", r, n)
    end

    health(st, lost)
  end

  defp sum(counts, outcome),
    do: for({{_, ^outcome}, n} <- counts, reduce: 0, do: (acc -> acc + n))

  defp health(st, lost) do
    lost = if lost > 0, do: ["it fell behind, #{lost} items were dropped"], else: []
    messages = st.problems |> Map.values() |> Enum.uniq() |> Kernel.++(lost)
    dest = st.arg.inst.name
    for m <- messages, do: Logger.warning("OTel forwarding to #{dest}: #{m}")

    if messages != [],
      do: Otel.store(st.arg.env_id, :logs, log_request(dest, messages))

    if st.counts != %{} or st.lag.bytes > 0,
      do: Otel.store(st.arg.env_id, :metrics, metrics_request(st, dest))
  end

  defp log_request(dest, messages) do
    at = Integer.to_string(System.os_time(:nanosecond))

    records =
      for m <- messages do
        %{
          "timeUnixNano" => at,
          "severityNumber" => 13,
          "severityText" => "WARN",
          "body" => %{"stringValue" => "forward to #{dest}: #{m}"},
          "attributes" => Item.kv(%{"destination" => dest})
        }
      end

    %{"resourceLogs" => [Map.put(resource(), "scopeLogs", [%{"logRecords" => records}])]}
  end

  defp metrics_request(st, dest) do
    at = Integer.to_string(System.os_time(:nanosecond))

    point = fn n, labels ->
      %{
        "timeUnixNano" => at,
        "asDouble" => n * 1.0,
        "attributes" => Item.kv(Map.put(labels, "destination", dest))
      }
    end

    by = fn counts, fun -> Enum.group_by(counts, fn {{_, o}, _} -> fun.(o) end, &elem(&1, 1)) end

    items =
      for {o, ns} <- by.(st.counts, &(&1 |> String.split(".") |> hd())),
          do: point.(Enum.sum(ns), %{"outcome" => o})

    drops =
      for {"dropped." <> r, ns} <- by.(st.counts, & &1),
          do: point.(Enum.sum(ns), %{"reason" => r})

    sum = &%{"sum" => %{"aggregationTemporality" => 1, "isMonotonic" => true, "dataPoints" => &1}}

    metrics = [
      Map.put(sum.(items), "name", "ket.forward.items"),
      Map.put(sum.(drops), "name", "ket.forward.dropped"),
      %{
        "name" => "ket.forward.lag",
        "unit" => "s",
        "gauge" => %{"dataPoints" => [point.(st.lag.ms / 1000, %{})]}
      }
    ]

    %{
      "resourceMetrics" => [
        Map.put(resource(), "scopeMetrics", [%{"metrics" => metrics}])
      ]
    }
  end

  defp resource,
    do: %{
      "resource" => %{
        "attributes" =>
          Item.kv(%{"service.name" => "ket", "service.instance.id" => to_string(node())})
      }
    }
end
