defmodule Ket.Keys.Cache do
  @moduledoc """
  Per-node key tables, and the server that applies the `keys:all` broadcasts (`Ket.Keys`) and keeps them in sync.

  `:ket_keys_by_hash` rows: `{hash, actor, key_id, org_id, project_id, env_id, expires_at_us, limits}`. `limits` is
  `{surfaces, cidrs}` for the R-19 restricted kinds (`pat`, `sat`, `sk`; 01 §4.3: the subset of `rest`, `mcp`, `git`,
  `sdk` the key may be used on and its compiled IP allowlist) and `:any` for the others; `{{:bound, binding}, cidrs}` for a bound key (28 §6.1). The actor carries the
  compiled grants (`Ket.Keys.Grants`).
  `:ket_identity` rows: `{env_id, [{kid, secret}], require_verified_identity, version}` (`environments.config_version`) for Ket user tokens (01 §4.7).
  `:ket_keys_used` collects `{key_id, last_used_us, ip}`, flushed to `api_keys.last_used_at`/`last_used_ip` every 60 s.
  `:ket_keys_deprecated` collects `{key_id, called_us, op}` (the newest call of a deprecated Op per key), flushed to
  `api_keys.last_deprecated_call_at`/`last_deprecated_op` by the same flush (08 §3.2: one write per minute per key).
  `:ket_keys_usage` counts calls as `{{key_id, hour_s, op, surface, ip}, calls, errors}` (#146 `keys.usage`), added
  to `api_key_usage` by the same flush, which also drops rows older than 90 days.
  `:ket_keys_dead` holds `{hash | {scope, id}, monotonic_ms}` for revoked keys and evicted scopes, so a reload that read
  the DB before the revocation committed, or a `{:put}` that arrives late, cannot bring them back.

  The tables belong to a tiny owner process started before the server (`child_spec/1`), so they outlive a server crash.
  The server never touches the DB itself: reloads and flushes run in tasks, so broadcasts apply at once even while the
  DB is slow or locked.

  Anti-entropy (01 §5.5): every 10 s a cheap fingerprint (`max(inserted_at)`, `max(revoked_at)`, `max(updated_at)` of `api_keys`, newest
  `deleted_at` of orgs, projects, environments) is read and the snapshot reloaded only when it moved; every
  30th cycle and after a `:nodeup` (jittered) the snapshot is reloaded in full.
  """
  use GenServer
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Keys.{Grants, Key}

  @by_hash :ket_keys_by_hash
  @used :ket_keys_used
  @deprecated_calls :ket_keys_deprecated
  @usage :ket_keys_usage
  @usage_days 90
  @usage_batch 500
  @dead :ket_keys_dead
  @identity :ket_identity
  @topic "keys:all"
  @flush_ms 60_000
  # anti-entropy: 01 S5.5 step 5 (10 s) covers broadcasts missed in a netsplit
  @reload_ms 10_000
  # shortcut: a change whose timestamp is not above the last fingerprint (clock skew between nodes, a long transaction)
  # waits for the full reload; move to a version column if that window matters
  @full_every 30
  @nodeup_jitter_ms 5_000
  @warn_ms 60_000
  # readiness fails after this long without a successful load (01 §12 names no value), so the LB drains a node
  # that can no longer see revocations
  @stale_ms 300_000
  # a lagging libsql replica may still show a revoked key as live for a while after its broadcast
  @dead_ms 300_000

  def topic, do: @topic

  @doc "A supervisor of the table owner and the server (`load: true` loads from the app DB)."
  def child_spec(opts) do
    children = [
      %{id: :tables, start: {Agent, :start_link, [&__MODULE__.new_tables/0]}},
      %{id: :server, start: {GenServer, :start_link, [__MODULE__, opts, [name: __MODULE__]]}}
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      # new (empty) tables restart the server too, so it reloads and readiness reports not loaded until then
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @doc false
  def new_tables do
    for t <- [@by_hash, @used, @deprecated_calls, @usage, @dead, @identity] do
      :ets.new(t, [:set, :named_table, :public, read_concurrency: true, write_concurrency: true])
    end

    :ok
  end

  @doc """
  Builds a table row from a `Ket.Keys.Key` (the one place `scopes: ["all"]` becomes `:all`). `env_projects`
  (`env_…` → `prj_…`) lets env-scoped grants reach project-level resources. A key with `grants` ignores its
  legacy `scopes`; a key without keeps the legacy `scopes`/`env_ids` path unchanged (01 §4.5). A malformed grant
  list loads as no permission and counts on `[:ket, :keys, :invalid_grants]`. A `shr` key takes `share`, its
  `ket_shares` row (21 §8.2): the actor carries the share's scope and no scopes of its own (`Ket.Ops.PeerGate`).
  """
  def row(key, project_id, env_projects \\ %{}, share \\ nil)

  def row(%{kind: :shr} = key, project_id, _env_projects, share) do
    actor = %Ket.Actor{
      kind: :peer,
      id: key.share_id,
      org_id: key.org_id,
      scopes: [],
      env_ids: share.envs || :all,
      key_kind: :shr,
      share: Map.drop(share, [:ip_allow])
    }

    expires =
      [key.expires_at, share.expires_at]
      |> Enum.reject(&is_nil/1)
      |> Enum.min(DateTime, fn -> nil end)

    {key.token_hash, actor, key.id, key.org_id, project_id, key.env_id,
     expires && DateTime.to_unix(expires, :microsecond),
     {List.wrap(key.surfaces), Grants.compile_cidrs(share.ip_allow)}}
  end

  def row(key, project_id, env_projects, _share) do
    actor = %Ket.Actor{
      kind: actor_kind(key.kind),
      # rotation keeps the audit identity: the family (01 §4.3)
      id: if(key.kind == :pat, do: key.member_id, else: key.family_id || key.id),
      org_id: key.org_id,
      on_behalf_of: if(key.kind in [:mcp, :agt], do: key.member_id),
      scopes: scopes(key),
      env_ids: if(key.env_id, do: [key.env_id], else: :all),
      key_kind: key.kind,
      grants: grants(key, env_projects)
    }

    expires = key.expires_at && DateTime.to_unix(key.expires_at, :microsecond)
    {key.token_hash, actor, key.id, key.org_id, project_id, key.env_id, expires, limits(key)}
  end

  defp limits(key) do
    cond do
      key.binding != nil ->
        {{:bound, key.binding}, Grants.compile_cidrs(key.ip_allow)}

      key.kind in Key.restricted_kinds() ->
        {List.wrap(key.surfaces), Grants.compile_cidrs(key.ip_allow)}

      # 07 §4.10 audience: an OAuth access token is valid on /mcp only
      key.kind == :mcp ->
        {["mcp"], Grants.compile_cidrs(key.ip_allow)}

      # 26 §9.2: a KRM token is valid on the agent API only (`/krm/v1/*`), with its own IP allowlist
      key.kind == :krm ->
        {["krm"], Grants.compile_cidrs(key.ip_allow)}

      true ->
        :any
    end
  end

  # an OAuth token keeps its granted scopes beside its restriction grants (07 §4.10: scopes ∩ restrictions ∩ RBAC)
  defp scopes(%{scopes: ["all"]}), do: :all
  defp scopes(%{kind: :mcp, scopes: scopes}), do: scopes
  defp scopes(%{grants: grants}) when grants != nil, do: :all
  defp scopes(%{scopes: scopes}), do: scopes

  defp grants(%{grants: nil}, _env_projects), do: :all

  defp grants(%{grants: grants}, env_projects) do
    case Grants.compile(grants, env_projects) do
      :invalid ->
        :telemetry.execute([:ket, :keys, :invalid_grants], %{count: 1}, %{})
        %{}

      compiled ->
        compiled
    end
  end

  defp actor_kind(kind) when kind in [:pk, :sk, :vk], do: :api_key
  defp actor_kind(:pat), do: :member
  defp actor_kind(:sat), do: :service_account
  defp actor_kind(:mcp), do: :mcp
  defp actor_kind(:agt), do: :agent
  defp actor_kind(:krm), do: :krm

  # a missing table (owner restarting) fails closed instead of raising
  def fetch(hash) do
    case :ets.lookup(@by_hash, hash) do
      [{stored, actor, key_id, _, _, _, expires, limits}] ->
        if :crypto.hash_equals(stored, hash),
          do: {:ok, actor, key_id, expires, limits},
          else: :error

      [] ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "The identity row of a live environment: `{:ok, [{kid, secret}], require_verified_identity}` or `:error`."
  def identity(env_id) do
    case :ets.lookup(@identity, env_id) do
      [{_, secrets, require?, _}] -> {:ok, secrets, require?}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  def touch(key_id, ip \\ nil) do
    :ets.insert(@used, {key_id, System.os_time(:microsecond), ip})
  rescue
    ArgumentError -> :error
  end

  @doc "Notes a call of deprecated Op `op` by `key_id` (the newest wins until the next flush)."
  def note_deprecated(key_id, op) do
    :ets.insert(@deprecated_calls, {key_id, System.os_time(:microsecond), op})
    :ok
  rescue
    ArgumentError -> :error
  end

  @doc "Counts one call of `key_id` (`op` an Op name or a surface; `surface` and `ip` nil when unknown)."
  def count(key_id, op, surface, ip, ok?) do
    hour = div(System.os_time(:second), 3600) * 3600
    k = {key_id, hour, op, to_string(surface || ""), ip || ""}
    :ets.update_counter(@usage, k, [{2, 1}, {3, if(ok?, do: 0, else: 1)}], {k, 0, 0})
    :ok
  rescue
    ArgumentError -> :error
  end

  @doc """
  Adds the counted calls to `api_key_usage` (`ON CONFLICT` increments) and drops rows older than #{@usage_days}
  days; returns the number of rows written. On failure the counts go back into the table for the next flush.
  """
  def flush_usage do
    # take/2 removes each row atomically: a call counted meanwhile starts a new row
    taken = for {k, _, _} <- :ets.tab2list(@usage), row <- :ets.take(@usage, k), do: row
    write_usage(taken)
  rescue
    ArgumentError -> 0
  end

  defp write_usage(taken) do
    cutoff = DateTime.add(DateTime.utc_now(), -@usage_days * 86_400, :second)
    Ket.Repo.delete_all(from(u in Ket.Keys.Usage, where: u.hour < ^cutoff))
    upsert_usage(taken)
  rescue
    e ->
      for {k, c, n} <- taken, do: :ets.update_counter(@usage, k, [{2, c}, {3, n}], {k, 0, 0})
      Logger.error("key usage flush failed: #{Exception.message(e)}")
      0
  end

  defp upsert_usage([]), do: 0

  defp upsert_usage(taken) do
    now = DateTime.utc_now()
    # a malformed id would fail the cast of the whole batch (and come back on every flush)
    ids =
      taken
      |> Enum.map(&elem(elem(&1, 0), 0))
      |> Enum.uniq()
      |> Enum.filter(&match?({:ok, _}, Ket.ID.decode(&1, "key")))

    # a key row that is gone would fail the whole batch on the foreign key
    live =
      from(k in Key, where: k.id in ^ids, select: k.id)
      |> Ket.Repo.all()
      |> MapSet.new()

    rows =
      for {{key_id, _, _, _, _}, _, _} = entry <- taken,
          MapSet.member?(live, key_id),
          do: usage_row(entry, now)

    for chunk <- Enum.chunk_every(rows, @usage_batch) do
      Ket.Repo.insert_all(Ket.Keys.Usage, chunk,
        on_conflict:
          from(u in Ket.Keys.Usage,
            update: [
              inc: [calls: fragment("EXCLUDED.calls"), errors: fragment("EXCLUDED.errors")],
              set: [last_at: fragment("EXCLUDED.last_at")]
            ]
          ),
        conflict_target: [:key_id, :hour, :op, :surface, :ip]
      )
    end

    length(rows)
  end

  defp usage_row({{key_id, hour, op, surface, ip}, calls, errors}, now) do
    hour = DateTime.from_unix!(hour * 1_000_000, :microsecond)

    # shortcut: last_at is the flush time (capped to the hour), up to 60 s late; exact needs a per-call write
    last = Enum.min([now, DateTime.add(hour, 3_599_999_999, :microsecond)], DateTime)

    %{
      key_id: key_id,
      hour: hour,
      op: op,
      surface: surface,
      ip: ip,
      calls: calls,
      errors: errors,
      last_at: last
    }
  end

  @doc "Applies a `keys:all` message to this node's table."
  def apply_change({:put, row}), do: put(row)
  def apply_change({:revoke, hash}), do: delete(hash)
  def apply_change({:evict, scope, id}), do: evict(scope, id)
  def apply_change({:identity, row}), do: put_identity(row)

  @doc "Inserts rows, except revoked keys and keys of evicted scopes."
  def put(rows) do
    rows = rows |> List.wrap() |> Enum.reject(&dead?/1)
    :ets.insert(@by_hash, rows)
    # a revoke or evict applied between the check and the insert
    for row <- rows, dead?(row), do: :ets.delete(@by_hash, elem(row, 0))
    :ok
  end

  # an evicted env never comes back (its keys are dead), so the row is not re-checked against @dead
  # broadcasts are unordered across nodes: an older row (a rotated-out secret) never replaces a newer one.
  # shortcut: lookup-then-insert is not atomic (the writer applies its own row outside this GenServer); a lost race
  # leaves the older row until the next reload, which rereads the DB version.
  defp put_identity({env_id, _, _, version} = row) do
    newer? =
      case :ets.lookup(@identity, env_id) do
        [{_, _, _, v}] -> version >= v
        [] -> true
      end

    if newer? and not :ets.member(@dead, {:env, env_id}), do: :ets.insert(@identity, row)
    :ok
  end

  def delete(hash) do
    :ets.insert(@dead, {hash, now()})
    :ets.delete(@by_hash, hash)
  end

  def evict(scope, id) do
    :ets.insert(@dead, {{scope, id}, now()})
    if scope == :env, do: :ets.delete(@identity, id)
    pos = %{org: 4, project: 5, env: 6}[scope]
    :ets.select_delete(@by_hash, [{:erlang.make_tuple(8, :_, [{pos, id}]), [], [true]}])
  end

  defp dead?({hash, _, _, org, project, env, _, _}) do
    Enum.any?([hash, {:org, org}, {:project, project}, {:env, env}], &:ets.member(@dead, &1))
  end

  @doc """
  Reloads now in the calling process (`:full`, or `:check` = only if the fingerprint moved), as the periodic reload
  would. Tests use it to simulate a missed broadcast.
  """
  def reload_now(mode \\ :full) do
    result = reload(mode, GenServer.call(__MODULE__, :fingerprint))
    GenServer.call(__MODULE__, {:reloaded, result})
  end

  @doc "Readiness: `:ok` once a snapshot loaded and the last successful load is at most `max_age_ms` old."
  def check(max_age_ms \\ @stale_ms) do
    case GenServer.call(__MODULE__, :loaded_at) do
      nil -> {:error, :not_loaded}
      at -> if now() - at <= max_age_ms, do: :ok, else: {:error, :stale}
    end
  end

  @doc """
  Writes the collected `last_used_at` values in one update, never moving one backwards; returns the number of keys.
  On failure the values go back into the table for the next flush.
  """
  def flush do
    {entries, bad} =
      @used
      |> :ets.tab2list()
      |> Enum.split_with(&match?({:ok, _}, Ket.ID.decode(elem(&1, 0), "key")))

    # a malformed id would fail the cast of the whole update (and come back on every flush)
    Enum.each(bad, &:ets.delete_object(@used, &1))
    flush_deprecated()
    if entries == [], do: 0, else: write_used(entries)
  rescue
    ArgumentError -> 0
  end

  # one update per key: few keys call deprecated Ops, and each carries its own op name
  defp flush_deprecated do
    for {key_id, us, op} = entry <- :ets.tab2list(@deprecated_calls) do
      :ets.delete_object(@deprecated_calls, entry)

      if match?({:ok, _}, Ket.ID.decode(key_id, "key")),
        do: write_deprecated(entry, key_id, DateTime.from_unix!(us, :microsecond), op)
    end
  end

  defp write_deprecated(entry, key_id, at, op) do
    Ket.Repo.update_all(
      from(k in Ket.Keys.Key,
        where:
          k.id == ^key_id and
            (is_nil(k.last_deprecated_call_at) or k.last_deprecated_call_at < ^at)
      ),
      set: [last_deprecated_call_at: at, last_deprecated_op: op]
    )
  rescue
    e ->
      :ets.insert_new(@deprecated_calls, entry)
      Logger.error("key deprecated-call flush failed: #{Exception.message(e)}")
  end

  defp write_used(entries) do
    # delete_object keeps a newer touch that raced in
    Enum.each(entries, &:ets.delete_object(@used, &1))
    ids = Enum.map(entries, &elem(&1, 0))

    # shortcut: one timestamp (the batch's newest use) for every key, so last_used_at may read up to 60 s late;
    # per-key values need a dialect-specific VALUES join
    ts = entries |> Enum.map(&elem(&1, 1)) |> Enum.max() |> DateTime.from_unix!(:microsecond)

    Ket.Repo.update_all(
      from(k in Ket.Keys.Key,
        where: k.id in ^ids and (is_nil(k.last_used_at) or k.last_used_at < ^ts)
      ),
      set: [last_used_at: ts]
    )

    # one update per peer IP: keys mostly call from few addresses
    for {ip, group} <- Enum.group_by(entries, &elem(&1, 2), &elem(&1, 0)), is_binary(ip) do
      Ket.Repo.update_all(from(k in Ket.Keys.Key, where: k.id in ^group), set: [last_used_ip: ip])
    end

    length(entries)
  rescue
    e ->
      Enum.each(entries, &:ets.insert_new(@used, &1))
      Logger.error("key last_used flush failed: #{Exception.message(e)}")
      0
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    Process.send_after(self(), :flush, @flush_ms)
    if opts[:load], do: :net_kernel.monitor_nodes(true)
    timer = if opts[:load], do: Process.send_after(self(), :tick, 0)

    {:ok,
     %{
       load: !!opts[:load],
       timer: timer,
       task: nil,
       cycle: 0,
       full: true,
       fp: nil,
       loaded_at: nil,
       warned: false
     }}
  end

  @impl true
  def handle_info(:tick, %{task: nil} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    mode = if state.full or rem(state.cycle, @full_every) == 0, do: :full, else: :check
    fp = state.fp
    task = Task.async(fn -> reload(mode, fp) end)
    {:noreply, %{state | task: task.ref, timer: nil, full: false, cycle: state.cycle + 1}}
  end

  def handle_info(:tick, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil} |> reloaded(result) |> schedule(result)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: ref} = state),
    do: {:noreply, %{state | task: nil} |> reloaded(:error) |> schedule(:error)}

  # a reconnecting node may have missed broadcasts: a full reload soon, jittered so the cluster does not reload at once
  def handle_info({:nodeup, _}, %{load: true, full: false} = state) do
    state = %{state | full: true}

    if state.task do
      {:noreply, state}
    else
      if state.timer, do: Process.cancel_timer(state.timer)
      timer = Process.send_after(self(), :tick, :rand.uniform(@nodeup_jitter_ms))
      {:noreply, %{state | timer: timer}}
    end
  end

  def handle_info(:flush, state) do
    Task.start(fn ->
      flush()
      flush_usage()
    end)

    Process.send_after(self(), :flush, @flush_ms)
    {:noreply, state}
  end

  def handle_info({:put, _} = msg, state), do: also(state, apply_change(msg))
  def handle_info({:revoke, _} = msg, state), do: also(state, apply_change(msg))
  def handle_info({:evict, _, _} = msg, state), do: also(state, apply_change(msg))
  def handle_info({:identity, _} = msg, state), do: also(state, apply_change(msg))
  def handle_info(_, state), do: {:noreply, state}

  defp also(state, _applied), do: {:noreply, state}

  @impl true
  def handle_call(:fingerprint, _from, state), do: {:reply, state.fp, state}
  def handle_call(:loaded_at, _from, state), do: {:reply, state.loaded_at, state}

  def handle_call({:reloaded, result}, _from, state),
    do: {:reply, if(result == :error, do: :error, else: :ok), reloaded(state, result)}

  @impl true
  def terminate(_reason, _state) do
    flush()
    flush_usage()
  end

  defp reloaded(state, {:ok, fp}), do: %{state | fp: fp, loaded_at: now(), warned: false}

  defp reloaded(state, :error) do
    if state.loaded_at && not state.warned && now() - state.loaded_at > @warn_ms do
      Logger.warning(
        "key snapshot is #{div(now() - state.loaded_at, 1000)} s old: reloads keep failing"
      )

      %{state | warned: true}
    else
      state
    end
  end

  # a node that cannot reach the DB retries soon rather than authenticating nothing
  defp schedule(state, result) do
    delay = if result == :error, do: 1_000, else: @reload_ms
    %{state | timer: Process.send_after(self(), :tick, delay)}
  end

  defp reload(mode, last_fp) do
    t0 = now()
    # read before the snapshot: a change committed in between moves the next fingerprint
    fp = fingerprint()
    if mode == :full or fp != last_fp, do: load_snapshot(t0)
    {:ok, fp}
  rescue
    e ->
      Logger.error("key snapshot load failed: #{Exception.message(e)}")
      :error
  end

  defp fingerprint do
    keys =
      Ket.Repo.one(
        from(k in Ket.Keys.Key,
          select: {max(k.inserted_at), max(k.revoked_at), max(k.updated_at)}
        )
      )

    scopes =
      for t <- ["orgs", "projects", "environments"],
          do: Ket.Repo.one(from(r in t, select: max(r.deleted_at)))

    # identity secret rotations and setting changes bump environments.updated_at
    envs = Ket.Repo.one(from(e in "environments", select: max(e.updated_at)))
    {keys, scopes, envs}
  end

  # Insert the fresh snapshot first, then drop only rows that existed before the load and are not in it,
  # so a lookup never sees an empty table and a row broadcast during the load survives.
  defp load_snapshot(t0) do
    before = :ets.select(@by_hash, [{{:"$1", :_, :_, :_, :_, :_, :_, :_}, [], [:"$1"]}])
    rows = Ket.Keys.load()
    put(rows)
    fresh = MapSet.new(rows, &elem(&1, 0))
    for hash <- before, not MapSet.member?(fresh, hash), do: :ets.delete(@by_hash, hash)
    load_identity()
    :ets.select_delete(@dead, [{{:_, :"$1"}, [{:<, :"$1", t0 - @dead_ms}], [true]}])
  end

  defp load_identity do
    before = :ets.select(@identity, [{{:"$1", :_, :_, :_}, [], [:"$1"]}])
    rows = Ket.Keys.load_identity()
    Enum.each(rows, &put_identity/1)
    fresh = MapSet.new(rows, &elem(&1, 0))
    for env <- before, not MapSet.member?(fresh, env), do: :ets.delete(@identity, env)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
