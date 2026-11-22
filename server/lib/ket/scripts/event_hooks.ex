defmodule Ket.Scripts.EventHooks do
  @moduledoc """
  Event hooks from ingest (03 §6.3, 02 §6.9): `events.trigger:<name>` (sync) and `events.trigger.background:<name>`.
  `Ket.Ingest.FanOut` calls `sync/2` after the WAL ack and before the 200, and `background/2` after the response;
  neither runs for `/import` batches.

  Events of an app user go through the user's shard owner, one `Ket.Shard.dispatch_events/4` call per user per
  batch: the owner dedupes by event uuid (a retried batch, a batch retried to another edge node, a replayed WAL
  range: none re-runs a hook or re-counts), increments the user's counter of the event name (`ctx.userTriggerCount`)
  and queues the sync invocation on the user's lane, so a user's sync hooks run one at a time in trigger order and
  each sees the User Store writes of the previous one. `.background` invocations start at once, unordered. An event
  with both variants is dispatched once, from `sync/2`, so both share one dedupe and one count.

  `sync/2` waits for the sync invocations of the batch until the largest handler timeout among them, capped by
  `KET_INGEST_SYNC_HOOK_MAX_MS` (`config :ket, :ingest, sync_hook_max_ms:`, default 1000), and returns
  `%{ok, timed_out, failed}` per event (duplicates count nowhere; an invocation still running at the cap counts
  as `timed_out` and keeps running: the lane is what sync means, 03 §6.3). A failed or timed-out hook never rejects
  an event. The waiting happens in a collector process, so late outcomes never reach the request process.

  Anonymous events (no app user): no counter (`userTriggerCount` 0) and no lane; they dedupe by uuid in a per-node
  table on the receiving edge node (1M uuids, two generations) and run from there.

  ctx (`EventContext`): `event` (`id` `evt_<hex>`, `name`, `ts`, `receivedAt`, `props`, `sessionId`, `deviceId`,
  `source`, `context`), `client` (the client slug or nil), `userTriggerCount`, `user` (`Ket.Scripts.HookUser`, with
  `verified` from the event's identity flag and `counts[name]` the trigger count) and `data` (`$script_data` of a
  script-emitted event). A script-emitted event carries its loop-protection origin (`Ket.Scripts.Dispatch.origin/1`).
  The bridge gets the app user only for verified events (01 §4.7). The idempotency key of each invocation derives
  from the event uuid, so User Store writes of a re-delivered invocation are no-ops (03 §6.3).

  Counter bootstrap (03 §19): a counter the owner does not have yet starts from the stored history of the user
  (`config :ket, Ket.Scripts.EventHooks, counts_source: mod`, `c:event_counts/3`; `Ket.Scripts.EventHooks.StoredCounts`
  reads ClickHouse `user_event_counts`); without a source it starts at 0.
  """
  require Logger

  alias Ket.Ingest.EnvConfig
  alias Ket.Scripts.{Dispatch, HookCatalog, HookUser}
  alias Ket.Scripts.Dispatch.Registry

  @doc "The stored per-user count of each of `names` (missing names count 0)."
  @callback event_counts(env_id :: String.t(), user_id :: String.t(), names :: [String.t()]) ::
              %{String.t() => non_neg_integer()}

  @sync_max_ms 1_000
  @shard_timeout_ms 5_000
  @concurrency 32
  @anon :ket_hook_anon_seen
  @anon_cap 1_000_000

  @doc "Runs the sync event hooks of a batch (and the `.background` ones of the same events); nil when none."
  @spec sync(map(), [tuple()]) :: nil | %{ok: integer(), timed_out: integer(), failed: integer()}
  def sync(%{import?: true}, _rows), do: nil

  def sync(ctx, rows) do
    case Enum.filter(hooked(ctx, rows), & &1.sync) do
      [] ->
        nil

      items ->
        wait = wait_ms(items)
        task = Task.async(fn -> collect(ctx.env_id, items, wait) end)

        # bounded: every shard call of the collector ends by its shared deadline `wait` from now, and so does the wait
        Task.await(task, :infinity)
    end
  end

  @doc "Dispatches the `.background` hooks of the events that have no sync hook (those went with `sync/2`)."
  @spec background(map(), [tuple()]) :: :ok
  def background(%{import?: true}, _rows), do: :ok

  def background(ctx, rows) do
    case Enum.filter(hooked(ctx, rows), &(&1.background and not &1.sync)) do
      [] ->
        :ok

      items ->
        _ = dispatch(ctx.env_id, items, nil, nil)
        :ok
    end
  end

  # --- which events are hooked ------------------------------------------------------------------------------------

  defp hooked(ctx, rows) do
    case Registry.entry(ctx.env_id) do
      {_, %{events: names, hooks: hooks}} ->
        for row <- rows, i = item(ctx, row, names, hooks), do: i

      nil ->
        []
    end
  end

  defp item(ctx, row, names, hooks) do
    {ev, cols} = wal_form(row)
    name = elem(ev, 0)

    if MapSet.member?(names, name) do
      sync = Map.get(hooks, "events.trigger:" <> name)
      background = Map.has_key?(hooks, "events.trigger.background:" <> name)

      if sync || background,
        do: %{
          payload: payload(ctx, ev, cols),
          sync: sync != nil,
          handlers: if(sync, do: elem(sync, 2), else: []),
          background: background
        }
    end
  end

  defp wal_form({ev, %{} = cols}), do: {ev, cols}
  defp wal_form(ev), do: {ev, %{}}

  defp wait_ms(items) do
    cap = Application.get_env(:ket, :ingest, [])[:sync_hook_max_ms] || @sync_max_ms
    {:ok, family} = HookCatalog.family("events.trigger")
    v = HookCatalog.variant(family, :sync)

    items
    |> Enum.flat_map(& &1.handlers)
    |> Enum.map(&min(&1[:timeout_ms] || v.default_timeout_ms, v.max_timeout_ms))
    |> Enum.max(fn -> 0 end)
    |> min(cap)
  end

  # --- dispatch ---------------------------------------------------------------------------------------------------

  # a failure here must not fail the ingest request (the events are already durable)
  defp collect(env_id, items, wait) do
    stop = now() + wait
    waiting = dispatch(env_id, items, self(), stop)
    await(waiting, stop, %{ok: 0, timed_out: 0, failed: 0})
  rescue
    e ->
      Logger.error("ket event hooks: sync dispatch failed (#{inspect(e.__struct__)})")
      %{ok: 0, timed_out: 0, failed: length(items)}
  end

  # returns `%{trigger => true}` of the sync invocations that report to `collector`, plus `{:failed | :timed_out,
  # user_id} => n` entries for events whose dispatch failed outright or was not started by the deadline `stop`
  # (monotonic ms; nil: each owner call gets #{@shard_timeout_ms} ms)
  defp dispatch(env_id, items, collector, stop) do
    {anon, users} = Enum.split_with(items, &(&1.payload.app_user_id == nil))
    # no distinct id at all (cannot come from the edge decoders): nothing to key a dedupe on
    anon = Enum.reject(anon, &(&1.payload.user == nil))
    waiting = Enum.reduce(anon, %{}, &anon(env_id, &1, collector, &2))

    users
    |> Enum.group_by(& &1.payload.user.id)
    |> Task.async_stream(&owner(env_id, &1, collector, stop),
      max_concurrency: @concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(waiting, fn {:ok, w}, acc -> Map.merge(acc, w) end)
  end

  defp owner(env_id, {user_id, items}, collector, stop) do
    sync = for i <- items, i.sync, into: %{}, do: {i.payload.uuid, i.payload.trigger}

    case if(stop, do: stop - now(), else: @shard_timeout_ms) do
      left when left <= 0 -> skipped(:timed_out, user_id, map_size(sync))
      left -> owner_call(env_id, user_id, items, collector, sync, left)
    end
  end

  defp owner_call(env_id, user_id, items, collector, sync, timeout) do
    entries = Enum.map(items, &entry(&1, collector))

    case Ket.Shard.dispatch_events(env_id, user_id, entries,
           counts: counts(env_id, user_id),
           timeout: timeout
         ) do
      {:ok, %{accepted: accepted}} ->
        for {u, _n} <- accepted, t = sync[u], collector, into: %{}, do: {t, true}

      # the owner may have accepted them: its lane still reports to the collector until the deadline
      {:error, %{details: %{may_have_applied: true}}} ->
        Logger.warning("ket event hooks: owner dispatch unconfirmed in time; hooks may still run")
        for {_, t} <- sync, collector, into: %{}, do: {t, true}

      {:error, %{code: :unavailable}} when collector != nil ->
        skipped(:timed_out, user_id, map_size(sync))

      {:error, e} ->
        Logger.warning("ket event hooks: owner dispatch failed (#{e.code}); hooks skipped")
        skipped(:failed, user_id, map_size(sync))
    end
  end

  defp entry(%{payload: p} = i, collector) do
    lane = if i.sync and collector, do: {__MODULE__, :lane, [collector, p]}
    spawn = if i.background, do: {__MODULE__, :spawned, [p]}
    {p.uuid, p.name, lane, spawn}
  end

  defp skipped(_kind, _user_id, 0), do: %{}
  defp skipped(kind, user_id, n), do: %{{kind, user_id} => n}

  defp counts(env_id, user_id) do
    case Application.get_env(:ket, __MODULE__, [])[:counts_source] do
      nil -> nil
      source -> &source.event_counts(env_id, user_id, &1)
    end
  end

  # anonymous: deduped on this node, run from here without counter or lane
  defp anon(env_id, item, collector, waiting) do
    p = item.payload

    if first_anon?(env_id, p.uuid),
      do: run_anon(item, p, collector, waiting),
      else: waiting
  end

  defp run_anon(item, p, collector, waiting) do
    if item.background, do: Task.start(fn -> spawned(:run, 0, p) end)

    if item.sync and collector do
      Task.start(fn -> lane(:run, 0, collector, p) end)
      Map.put(waiting, p.trigger, true)
    else
      waiting
    end
  end

  defp await(waiting, stop, acc) do
    {skipped, waiting} =
      Map.split_with(waiting, fn {k, _} ->
        match?({kind, _} when kind in [:failed, :timed_out], k)
      end)

    acc =
      Enum.reduce(skipped, acc, fn {{kind, _}, n}, acc -> Map.update!(acc, kind, &(&1 + n)) end)

    receive_outcomes(waiting, stop, acc)
  end

  defp receive_outcomes(waiting, _stop, acc) when map_size(waiting) == 0, do: acc

  defp receive_outcomes(waiting, stop, acc) do
    receive do
      {:ket_event_hook, t, outcome} when is_map_key(waiting, t) ->
        receive_outcomes(Map.delete(waiting, t), stop, bump(acc, outcome))
    after
      max(0, stop - now()) -> %{acc | timed_out: acc.timed_out + map_size(waiting)}
    end
  end

  defp bump(acc, :ok), do: %{acc | ok: acc.ok + 1}
  defp bump(acc, :timeout), do: %{acc | timed_out: acc.timed_out + 1}
  defp bump(acc, _), do: %{acc | failed: acc.failed + 1}

  # --- jobs (run by the owner's partition, `Ket.Shard.dispatch_events/4`) -------------------------------------------

  @doc false
  # a sync lane entry: invokes, then reports the outcome to the waiting collector
  def lane(:run, count, collector, p) do
    send(collector, {:ket_event_hook, p.trigger, invoke("events.trigger:", p, count)})
  end

  def lane({:dropped, reason}, _count, collector, p),
    do: send(collector, {:ket_event_hook, p.trigger, reason})

  @doc false
  def spawned(:run, count, p), do: invoke("events.trigger.background:", p, count)
  def spawned({:dropped, _}, _count, _p), do: :ok

  defp invoke(prefix, p, count) do
    opts = [trigger_id: p.trigger, user: p.app_user, origin: p.origin, inline: true]

    case Dispatch.run(p.env_id, prefix <> p.name, fn -> ctx(p, count) end, opts) do
      %Task{} = t -> outcome(Task.await(t, :infinity))
      out -> outcome(out)
    end
  rescue
    e ->
      Logger.error("ket event hooks: invocation failed (#{inspect(e.__struct__)})")
      :failed
  catch
    :exit, _ -> :failed
  end

  defp outcome({:ok, %{failures: fs}}) do
    cond do
      Enum.any?(fs, &(&1.status == :timeout)) -> :timeout
      fs != [] -> :failed
      true -> :ok
    end
  end

  defp outcome(out) when out in [:none, :ok] or (is_tuple(out) and elem(out, 0) == :ok), do: :ok
  defp outcome(_), do: :failed

  defp ctx(p, count) do
    user = HookUser.build(p.env_id, Map.put(p.user, :counts, %{p.name => count}))
    Map.merge(p.ctx, %{userTriggerCount: count, user: user})
  end

  # --- the event ----------------------------------------------------------------------------------------------------

  defp payload(ctx, ev, cols) do
    {name, ts, anon, app, ses, _ci, _consent, uuid, props, _set, _once, _unset, _groups, verified} =
      ev

    props = decode(props)
    verified = verified == true or ctx[:key_kind] == :sk

    user = user(ctx.env_id, app, anon)

    %{
      env_id: ctx.env_id,
      name: name,
      uuid: uuid,
      trigger: Ecto.UUID.load!(uuid),
      app_user_id: app,
      # the bridge acts for the app user only on verified events (01 §4.7)
      app_user: if(app && verified, do: app),
      origin: Dispatch.origin(props, ctx[:key_kind]),
      user: user && Map.merge(user, %{anonymous_id: anon, verified: verified}),
      ctx: %{
        event: %{
          id: "evt_" <> Base.encode16(uuid, case: :lower),
          name: name,
          ts: ts,
          receivedAt: received_at(cols[:received_at], ctx[:received_at] || ts),
          props: Map.drop(props, ~w($script_data $script_chain $script_depth)),
          sessionId: id("ses", ses),
          deviceId: id("dev", cols[:device_id]),
          source: source(ctx, props),
          context: context(cols)
        },
        client: client(ctx.env_id, cols[:client_id]),
        data: data(props["$script_data"])
      }
    }
  end

  # shortcut: the derived id, not the merge-canonical one (as UserKV and computed); resolve once #27's canonical
  # read is cheap on this path
  defp user(env_id, app, _anon) when is_binary(app),
    do: %{id: Ket.ID.derive_user(env_id, :app_user, app), app_id: app}

  defp user(env_id, nil, anon) when is_binary(anon),
    do: %{id: Ket.ID.derive_user(env_id, :anonymous, anon), app_id: nil}

  defp user(_env_id, _app, _anon), do: nil

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  defp data(%{} = data), do: data
  defp data(_), do: %{}

  defp received_at(%DateTime{} = at, _), do: DateTime.to_unix(at, :millisecond)
  defp received_at(_, fallback), do: fallback

  defp id(prefix, <<_::128>> = bin), do: Ket.ID.encode(prefix, bin)
  defp id(_prefix, _), do: nil

  defp source(_ctx, %{"$source" => "script"}), do: "script"
  defp source(_ctx, %{"$source" => "webhook"}), do: "webhook"
  defp source(%{key_kind: :sk}, _), do: "api"
  defp source(_ctx, _), do: "sdk"

  @context [
    os: :os,
    browser: :browser,
    deviceType: :device_type,
    country: :country_code,
    url: :url,
    appVersion: :app_version,
    locale: :locale
  ]

  defp context(cols),
    do: for({k, c} <- @context, v = cols[c], is_binary(v) and v != "", into: %{}, do: {k, v})

  defp client(_env_id, nil), do: nil

  defp client(env_id, cid) do
    Enum.find_value(EnvConfig.get(env_id).clients, fn {slug, id} ->
      id == cid && slug
    end)
  rescue
    _ -> nil
  end

  # --- anonymous dedupe (per node, two generations of at most @anon_cap / 2 each) ------------------------------------

  @doc false
  # called by `Ket.Scripts.Dispatch.Registry.create/0`, which every node runs
  def create_tables do
    if :ets.whereis(@anon) == :undefined do
      :ets.new(@anon, [:set, :public, :named_table, write_concurrency: true])
      :persistent_term.put({__MODULE__, :gen}, :atomics.new(2, []))
    end
  end

  defp first_anon?(env_id, uuid) do
    gen = :persistent_term.get({__MODULE__, :gen})
    g = :atomics.get(gen, 1)
    key = {env_id, uuid}

    :ets.member(@anon, key) == false and :ets.insert_new(@anon, {key, g}) and rotate(gen, g)
  rescue
    # no table on this node: no dedupe
    ArgumentError -> true
  end

  # a full generation retires the previous one (deleted off the request path)
  defp rotate(gen, g) do
    if :atomics.add_get(gen, 2, 1) >= div(@anon_cap, 2) and
         :atomics.compare_exchange(gen, 1, g, g + 1) == :ok do
      :atomics.put(gen, 2, 0)
      spawn(fn -> :ets.select_delete(@anon, [{{:_, :"$1"}, [{:<, :"$1", g}], [true]}]) end)
    end

    true
  end

  defp now, do: System.monotonic_time(:millisecond)
end
