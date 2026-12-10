defmodule KetSdk.Client do
  @moduledoc false
  # The batcher (SDK_SPEC.md §4, mirroring `packages/sdk-js/src/server.ts`): a memory queue, frozen KPK frames,
  # one request in flight (in a monitored process, so the GenServer never blocks and its mailbox drains), the
  # browser SDK's response table, and a drain on shutdown. Callers build and sanitize events in their own
  # process; nothing here raises into the host app.
  use GenServer
  require Logger

  alias KetSdk.{HTTP, JSON, Limits, Wire}

  @version Mix.Project.config()[:version]
  @kpk "application/vnd.ket.kpk"
  @max_batch 1000
  @hour 3_600_000
  @backoff_base 1000
  @backoff_cap 300_000
  @max_age 7 * 86_400_000
  @retryable [404, 405, 408, 421, 429]
  @stats [:dropped, :retries, :dropped_values]
  @ix %{dropped: 1, retries: 2, dropped_values: 3, errors: 4}
  @max_body 4 * 1024 * 1024
  @max_data 1024 * 1024
  @max_strings 65_536
  @compress_over 4096

  def child_spec(opts) do
    %{
      id: {__MODULE__, opts[:name]},
      start: {__MODULE__, :start_link, [opts]},
      shutdown: Keyword.get(opts, :shutdown_timeout, 30_000) + 1000
    }
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  # --- caller side ---

  @doc false
  def enqueue(name, fun) do
    case :persistent_term.get({KetSdk, name}, nil) do
      nil -> once(:not_started, "KetSdk #{inspect(name)} is not started: events are dropped")
      cfg -> safely(cfg, fn -> capture(name, cfg, fun.()) end)
    end

    :ok
  end

  defp safely(cfg, f) do
    f.()
  rescue
    e -> error(cfg, :capture, Exception.message(e))
  catch
    kind, reason -> error(cfg, :capture, inspect({kind, reason}))
  end

  defp error(cfg, kind, msg) do
    :counters.add(cfg.counters, @ix.errors, 1)
    once(kind, "event dropped: #{msg}")
  end

  defp capture(name, cfg, {event, c, props, extra}) do
    ev =
      %{
        event: event,
        ts: ts(c[:timestamp], cfg),
        anonymous_id: c[:anonymous_id],
        app_user_id: c[:user_id] || c[:distinct_id],
        session_id: c[:session_id],
        context: cfg.context,
        properties: props || %{}
      }
      |> put_opt(:uuid, c[:uuid])
      |> put_opt(:groups, c[:groups])
      |> put_opt(:consent, c[:consent] && KetSdk.consent_bits(c[:consent]))
      |> Map.merge(extra)

    with {:ok, ev} <- check(cfg, Limits.sanitize(ev)),
         {:ok, ev} <- before_send(cfg, ev) do
      push(name, cfg, ev)
    else
      {:drop, why} ->
        :counters.add(cfg.counters, @ix.dropped, 1)
        Logger.debug("[ket] event dropped: #{why}")

      :skip ->
        Logger.debug("[ket] event dropped by before_send")
    end
  end

  defp check(cfg, {:ok, ev, dv}) do
    :counters.add(cfg.counters, @ix.dropped_values, dv)
    {:ok, ev}
  end

  defp check(_, drop), do: drop

  defp before_send(%{before_send: nil}, ev), do: {:ok, ev}

  defp before_send(cfg, ev) do
    case cfg.before_send.(ev) do
      nil -> :skip
      out -> check(cfg, Limits.sanitize(out))
    end
  rescue
    _ ->
      once(:before_send, "before_send raised; the event is kept")
      {:ok, ev}
  end

  # the mailbox is bounded too: past max_queue (at least 1000) messages the event is dropped and counted
  defp push(name, cfg, ev) do
    pid = GenServer.whereis(name)

    case pid && Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n < max(cfg.max_queue, 1000) ->
        GenServer.cast(pid, {:event, ev})

      _ ->
        :counters.add(cfg.counters, @ix.dropped, 1)
    end
  end

  defp ts(nil, cfg), do: cfg.clock.()
  defp ts(%DateTime{} = t, _), do: DateTime.to_unix(t, :millisecond)
  defp ts(ms, _), do: ms

  defp put_opt(m, _, nil), do: m
  defp put_opt(m, k, v), do: Map.put(m, k, v)

  @doc false
  def once(kind, msg) do
    k = {KetSdk.Log, kind}

    if not :persistent_term.get(k, false) do
      :persistent_term.put(k, true)
      Logger.warning("[ket] " <> msg)
    end

    :ok
  end

  # --- server ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = opts[:name]
    counters = :counters.new(4, [:write_concurrency])
    clock = opts[:clock] || fn -> System.system_time(:millisecond) end

    cfg = %{
      context: [{"$lib", "ket-elixir"}, {"$lib_version", @version}],
      before_send: opts[:before_send],
      clock: clock,
      counters: counters,
      max_queue: Keyword.get(opts, :max_queue, 10_000),
      # what the request/response calls (`KetSdk.Annotations`) need
      api: %{
        host: String.trim_trailing(opts[:host], "/"),
        key: opts[:key],
        adapter: opts[:adapter] || HTTP.Httpc,
        timeout: Keyword.get(opts, :timeout, 10_000)
      }
    }

    :persistent_term.put({KetSdk, name}, cfg)

    {:ok,
     %{
       name: name,
       key: opts[:key],
       url: String.trim_trailing(opts[:host], "/") <> "/i/v1/batch",
       adapter: opts[:adapter] || HTTP.Httpc,
       flush_at: opts |> Keyword.get(:flush_at, 500) |> max(1) |> min(@max_batch),
       flush_ms: Keyword.get(opts, :flush_interval, 1000),
       max_queue: cfg.max_queue,
       timeout: Keyword.get(opts, :timeout, 10_000),
       shutdown_timeout: Keyword.get(opts, :shutdown_timeout, 30_000),
       clock: clock,
       counters: counters,
       queue: :queue.new(),
       qlen: 0,
       frames: [],
       sent: MapSet.new(),
       attempts: 0,
       next_at: 0,
       paused_until: 0,
       json: false,
       zip_ok: true,
       timer: nil,
       inflight: nil,
       waiters: [],
       closed: false
     }}
  end

  @impl true
  def handle_cast({:event, ev}, s) do
    s = %{s | queue: :queue.in(ev, s.queue), qlen: s.qlen + 1}

    s =
      if s.qlen > s.max_queue do
        add(s, :dropped, 1)
        Logger.debug("[ket] queue full: oldest event dropped")
        %{s | queue: :queue.drop(s.queue), qlen: s.qlen - 1}
      else
        s
      end

    {:noreply, if(s.qlen >= s.flush_at, do: pump(s), else: arm(s, s.flush_ms))}
  end

  @impl true
  def handle_call(:flush, from, s), do: {:noreply, pump(%{s | waiters: [from | s.waiters]})}

  def handle_call(:stats, _, s) do
    c = Map.new(@ix, fn {k, i} -> {k, :counters.get(s.counters, i)} end)
    frames = Enum.sum(Enum.map(s.frames, &length(&1.events)))
    {:reply, Map.merge(c, %{queued: s.qlen, framed: frames, paused: now(s) < s.paused_until}), s}
  end

  @impl true
  def handle_info(:tick, s), do: {:noreply, pump(%{s | timer: nil})}

  def handle_info({:DOWN, ref, :process, _, reason}, %{inflight: {_, ref, kill}} = s) do
    Process.cancel_timer(kill)
    res = with({:ket_result, r} <- reason, do: r, else: (other -> {:error, other}))
    {:noreply, %{s | inflight: nil} |> result(res) |> pump()}
  end

  # a request past its timeout is killed and counts as a network error
  def handle_info({:ket_kill, ref}, %{inflight: {pid, ref, _}} = s) do
    Process.exit(pid, :kill)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    deadline = System.monotonic_time(:millisecond) + s.shutdown_timeout
    s = %{s | closed: true, timer: nil}

    s =
      try do
        s |> await_inflight(deadline) |> drain(deadline)
      catch
        # a raising clock or adapter must not turn a shutdown into a crash report
        _, _ -> s
      end

    lost = s.qlen + Enum.sum(Enum.map(s.frames, &length(&1.events)))
    if lost > 0, do: Logger.warning("[ket] shutdown: #{lost} events not delivered")
    Enum.each(s.waiters, &GenServer.reply(&1, :ok))
    :persistent_term.erase({KetSdk, s.name})
    :ok
  end

  # --- the send loop ---

  defp pump(%{inflight: nil} = s) do
    now = now(s)
    f = List.first(s.frames)

    cond do
      now < s.paused_until or now < s.next_at -> idle(s)
      f == nil and s.qlen == 0 -> idle(s)
      f == nil -> s |> freeze(now) |> pump()
      now - f.created > @max_age -> s |> drop("older than 7 days") |> pump()
      true -> post(s, f, now)
    end
  end

  defp pump(s), do: s

  # nothing to send now: answer flush callers, and come back when the backoff or the interval ends
  defp idle(s) do
    Enum.each(s.waiters, &GenServer.reply(&1, :ok))
    s = %{s | waiters: []}
    if pending?(s), do: arm(s, max(blocked_for(s), s.flush_ms)), else: s
  end

  defp pending?(s), do: s.qlen > 0 or s.frames != []
  defp blocked_for(s), do: max(s.next_at, s.paused_until) - now(s)

  defp arm(%{timer: nil, closed: false} = s, ms),
    do: %{s | timer: Process.send_after(self(), :tick, max(ms, 0))}

  defp arm(s, _), do: s

  defp post(s, f, now) do
    {req, s} = request(s, f, now)
    adapter = s.adapter
    {pid, ref} = spawn_monitor(fn -> exit({:ket_result, HTTP.request(adapter, req)}) end)
    %{s | inflight: {pid, ref, Process.send_after(self(), {:ket_kill, ref}, s.timeout + 1000)}}
  end

  defp request(s, f, now) do
    {body, ctype} =
      if s.json,
        do: {json_body(f, now), "application/json"},
        else: {Wire.stamp(f.bytes, now, MapSet.member?(s.sent, f.id)), @kpk}

    req = %{
      method: :post,
      url: s.url,
      headers: [{"authorization", "Bearer " <> s.key}, {"content-type", ctype}],
      body: body,
      timeout: s.timeout
    }

    {req, %{s | sent: MapSet.put(s.sent, f.id)}}
  end

  defp result(%{frames: [f | rest]} = s, res) do
    status = with({:ok, st, _, _} <- res, do: st, else: (_ -> 0))

    cond do
      status in 200..299 ->
        reset(%{s | frames: rest, sent: MapSet.delete(s.sent, f.id)})

      status == 413 ->
        split(s, f, rest)

      status == 415 ->
        reencode(%{s | zip_ok: false}, f, rest)

      status == 400 and not s.json and String.contains?(elem(res, 3), "unsupported_wire_version") ->
        # for the life of this client; this batch is resent as JSON
        %{s | json: true}

      status in [401, 403] ->
        Logger.warning("[ket] ingest answered #{status}: sending paused for 1 h")
        %{s | paused_until: now(s) + @hour}

      status == 0 or status >= 500 or status in @retryable ->
        jitter = :rand.uniform() * min(@backoff_cap, @backoff_base * 2 ** min(s.attempts, 20))
        add(s, :retries, 1)
        wait = max(trunc(jitter), retry_after(res, now(s)))
        %{s | attempts: s.attempts + 1, next_at: now(s) + wait}

      true ->
        drop(s, "rejected with #{status}")
    end
  end

  # a batch of 2+ events: two halves with new batch ids and the original derived uuids made explicit
  defp split(s, f, rest) do
    if length(f.events) < 2 do
      drop(s, "a single event is over the size limit")
    else
      evs = with_uuids(f.events, f.id)
      {a, b} = Enum.split(evs, div(length(evs) + 1, 2))
      now = now(s)
      deflate? = s.zip_ok and not s.json

      with {:ok, fa, _} <- build(a, Wire.uuidv7(now), f.stats, deflate?, now),
           {:ok, fb, _} <- build(b, Wire.uuidv7(now), nil, deflate?, now) do
        frames = [%{fa | created: f.created}, %{fb | created: f.created + 1} | rest]
        reset(%{s | frames: frames, sent: MapSet.delete(s.sent, f.id)})
      else
        _ -> drop(s, "cannot be split further")
      end
    end
  end

  defp reencode(s, f, rest) do
    with false <- f.codec == :none or s.json,
         {:ok, nf, _} <- build(with_uuids(f.events, f.id), f.id, f.stats, false, now(s)) do
      %{s | frames: [%{nf | created: f.created} | rest]}
    else
      _ -> drop(s, "unsupported codec")
    end
  end

  # drops the head frame: its events count as dropped and its stats delta goes back to the counters
  defp drop(%{frames: [f | rest]} = s, why) do
    Logger.debug("[ket] batch #{f.id} dropped: #{why}")
    add(s, :dropped, length(f.events))
    for k <- @stats, do: add(s, k, Keyword.get(f.stats || [], k, 0))
    reset(%{s | frames: rest, sent: MapSet.delete(s.sent, f.id)})
  end

  defp reset(s), do: %{s | attempts: 0, next_at: 0}

  # moves up to 1000 queued events into a frozen frame (fewer when a limit says split)
  defp freeze(s, now) do
    n = min(s.qlen, @max_batch)
    {q0, q} = :queue.split(n, s.queue)
    evs0 = :queue.to_list(q0)
    freeze(%{s | queue: q, qlen: s.qlen - n}, evs0, Wire.uuidv7(now), n, now)
  end

  defp freeze(s, evs0, id, n, now) do
    {evs, back} = Enum.split(evs0, n)
    snap = for k <- @stats, do: {k, :counters.get(s.counters, @ix[k])}

    nonzero = for {k, v} <- snap, v != 0, do: {k, v}

    stats =
      case nonzero do
        [] ->
          nil

        st ->
          oldest = evs |> Enum.map(& &1.ts) |> Enum.min()
          st ++ [queue_len: s.qlen + length(evs0), oldest_ms: max(0, now - oldest)]
      end

    case build(evs, id, stats, s.zip_ok and not s.json, now) do
      :big when n > 1 ->
        freeze(s, evs0, id, div(n + 1, 2), now)

      r ->
        s = %{
          s
          | queue: :queue.join(:queue.from_list(back), s.queue),
            qlen: s.qlen + length(back)
        }

        case r do
          :big ->
            Logger.debug("[ket] event dropped: no frame can hold it")
            add(s, :dropped, 1)
            s

          {:ok, f, dv} ->
            for {k, v} <- snap, do: :counters.sub(s.counters, @ix[k], v)
            add(s, :dropped_values, dv)
            %{s | frames: s.frames ++ [f]}
        end
    end
  end

  # the frame for `evs`, or :big when a limit (or a malformed event) says it has to be split
  defp build(evs, id, stats, deflate?, now) do
    {body, rep} =
      Wire.encode_body(if stats, do: %{events: evs, sdk_stats: stats}, else: %{events: evs})

    {codec, data} =
      if deflate? and byte_size(body) >= @compress_over, do: zip(body), else: {:none, nil}

    if byte_size(body) > @max_body or rep.strings > @max_strings or
         byte_size(data || body) > @max_data do
      :big
    else
      bytes =
        Wire.encode_frame(body,
          batch_id: id,
          sent_at: now,
          event_count: length(evs),
          codec: codec,
          data: data
        )

      {:ok, %{id: id, created: now, events: evs, bytes: bytes, codec: codec, stats: stats},
       rep.dropped_values}
    end
  rescue
    e in ArgumentError ->
      once(:encode, "an event could not be encoded: #{Exception.message(e)}")
      :big
  end

  defp zip(body) do
    codec = if Wire.zstd?(), do: :zstd, else: :deflate_raw
    z = Wire.compress(body, codec)
    if byte_size(z) < byte_size(body), do: {codec, z}, else: {:none, nil}
  rescue
    _ -> {:none, nil}
  end

  defp with_uuids(evs, id) do
    evs
    |> Enum.with_index()
    |> Enum.map(fn {e, i} -> Map.put(e, :uuid, e[:uuid] || Wire.derive_uuid(e.ts, id, i)) end)
  end

  # the JSON fallback body (02 §5.2); same batch_id, explicit uuids
  defp json_body(f, now) do
    JSON.encode!(
      [batch_id: f.id, sent_at: JSON.iso_ms(now), events: with_uuids(f.events, f.id)] ++
        if(f.stats, do: [sdk_stats: f.stats], else: [])
    )
  end

  defp retry_after({:ok, _, headers, _}, now) do
    case HTTP.header(headers, "retry-after") do
      nil ->
        0

      v ->
        case Integer.parse(String.trim(v)) do
          {sec, ""} ->
            max(0, sec * 1000)

          _ ->
            case :httpd_util.convert_request_date(String.to_charlist(v)) do
              {{_, _, _}, {_, _, _}} = dt ->
                max(
                  0,
                  (:calendar.datetime_to_gregorian_seconds(dt) - 62_167_219_200) * 1000 - now
                )

              _ ->
                0
            end
        end
    end
  end

  defp retry_after(_, _), do: 0

  defp add(s, k, n), do: :counters.add(s.counters, @ix[k], n)
  defp now(s), do: s.clock.()

  # --- shutdown: the same loop, sending inline, waiting out backoffs until the deadline ---

  defp await_inflight(%{inflight: nil} = s, _), do: s

  defp await_inflight(%{inflight: {pid, ref, kill}} = s, deadline) do
    Process.cancel_timer(kill)

    res =
      receive do
        {:DOWN, ^ref, :process, _, {:ket_result, r}} -> r
        {:DOWN, ^ref, :process, _, other} -> {:error, other}
      after
        max(0, deadline - System.monotonic_time(:millisecond)) ->
          Process.exit(pid, :kill)
          {:error, :timeout}
      end

    result(%{s | inflight: nil}, res)
  end

  defp drain(s, deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    now = now(s)
    f = List.first(s.frames)

    cond do
      left <= 0 or now < s.paused_until or not pending?(s) ->
        s

      now < s.next_at ->
        Process.sleep(min(s.next_at - now, left))
        drain(s, deadline)

      f == nil ->
        s |> freeze(now) |> drain(deadline)

      now - f.created > @max_age ->
        s |> drop("older than 7 days") |> drain(deadline)

      true ->
        {req, s} = request(s, f, now)
        res = HTTP.request(s.adapter, %{req | timeout: min(req.timeout, max(left, 1))})
        s |> result(res) |> drain(deadline)
    end
  end
end
