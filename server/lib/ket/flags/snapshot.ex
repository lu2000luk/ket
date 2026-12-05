defmodule Ket.Flags.Snapshot do
  @moduledoc """
  Per-node flag snapshot of every environment in use (05 §6.1): the server-form payload loaded for remote
  evaluation (`Ket.Flags.Eval.load/1`) and the pre-rendered SDK payload (`/f/v1/rules`) with its etag and gzip.

  ETS layout (one row per flag, so evaluating one flag copies one flag):
  - `:ket_flags_snapshot` (set), one row per env: `{env_id, config_version, index, sdk}`; `index` maps each flag
    key to `{client_visible, server_locality}` (what `evaluate_all/3` filters on before reading flags);
  - `:ket_flags` (ordered_set), one row per flag: `{{env_id, key}, compiled_flag}` (`Ket.Flags.Eval`'s map);
  - `:ket_flag_sets` (ordered_set), the target sets (up to 1M ids each) out of the flag rows, so a read copies no
    set: one row `{{{env_id, digest}, id}}` per member plus a marker `{{{env_id, digest}, 0}}`; the compiled
    flag's target is `{:ets, :ket_flag_sets, {env_id, digest}}` (`digest` = sha256 of the sorted ids, so an unchanged
    set keeps its rows across reloads), tested with `:ets.member/2`.
  An evaluation reads the env row, then the requested flags and, transitively, their prerequisites. Only this
  process writes: flag rows first, then the env row, then deletes of removed flags, so a reader racing a reload may
  see a flag one version newer than the index, never a flag missing from it but still live.

  A miss builds in the caller (one caller per env at a time: the others wait and read its row) and is written by
  this process (the env's `cfg:` subscription is taken first, so no
  change between the read and the subscription is missed). A `{:cfg_changed, :flags, version}` on `"cfg:" <> env_id` newer than the row
  reloads the env after a 10 ms debounce (01 §5.5). A `{:flag_toggled, ...}` (`Ket.Flags.Store.toggle/4`) whose
  config version directly follows the row's patches that one flag in place, without recompiling (05 §4.4 kill
  switch fast path): `enabled` and `fv` in the compiled flag and in the SDK payload (re-encoded, new etag); the
  `:cfg_changed` that follows is then already covered. Every new version is announced node-locally as
  `{:flags_snapshot, env_id, version}` on `"flags_snapshot:" <> env_id`. A row is never replaced by an older one.

  Anti-entropy: every `recheck_ms` (default 30 s, `config :ket, #{inspect(__MODULE__)}, recheck_ms:`; `:infinity`
  turns it off) each loaded env's `config_version` is compared with the database and a stale env is reloaded, so a
  node that missed a broadcast converges. `recheck/0` runs one pass now.

  Property cohorts (`segments`) are not loaded: no cohort store exists yet, so `seg` rules never match.
  """
  use GenServer
  require Logger

  alias Ket.{Error, ID, Keys, Shard, Tenancy, UserKV}
  alias Ket.Flags.{Eval, Payload, Store}

  @table :ket_flags_snapshot
  @flags :ket_flags
  @sets :ket_flag_sets
  @call_ms 60_000
  @debounce_ms 10
  @recheck_ms 30_000
  # 05 §6.2: the profile fill waits at most this long, then request props are used
  @profile_ms 5
  # user context fields only Ket may fill (KEX `srv` data); a pk caller cannot supply them
  @server_user ~w(id kv counts profile flags offers firstSeen lastSeen cohorts)

  @type sdk :: %{version: integer(), etag: String.t(), payload: map(), gzip: binary()}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The node-local topic of an env's snapshot reloads."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "flags_snapshot:" <> env_id

  @doc "The SDK payload (05 §4.3, `server`-locality flags as stubs) with its etag and gzipped JSON."
  @spec payload(String.t()) :: {:ok, sdk()} | {:error, Error.t()}
  def payload(env_id) do
    with {:ok, {_, _, _, sdk}} <- fetch(env_id), do: {:ok, sdk}
  end

  @doc "The loaded server-form payload: `flags` maps a key to `Ket.Flags.Eval`'s compiled flag (`:id`, `:variants`, `:client_visible`, `:exp`, ...)."
  @spec loaded(String.t()) :: {:ok, integer(), Eval.Loaded.t()} | {:error, Error.t()}
  def loaded(env_id) do
    with {:ok, {_, version, _, _}} <- fetch(env_id),
         do: {:ok, version, %Eval.Loaded{flags: all(env_id), version: version}}
  end

  @doc "One compiled flag of the env (`nil` when it has none of that key)."
  @spec flag(String.t(), String.t()) :: {:ok, integer(), map() | nil} | {:error, Error.t()}
  def flag(env_id, key) do
    with {:ok, {_, version, _, _}} <- fetch(env_id), do: {:ok, version, one(env_id, key)}
  end

  @doc """
  Evaluates the env's flags for `ctx` (05 §4.4 steps 1-8; the SDK context of §6.2, string keys).

  Opts: `client_only` (only `client_visible` flags), `trusted` (default `not client_only`: an sk caller or Ket
  itself; false for a pk caller: the server-only context fields `user.id`, `user.kv`, `user.counts`,
  `user.profile`, `user.cohorts`, `user.firstSeen`, `user.lastSeen`, `geo` and `request` are dropped from `ctx` and
  the identity rule below applies), `user_token` (the `ket-user-token` of a pk caller), `keys` (nil = all; unknown or
  invisible keys are left out of the result), `now` (epoch ms), `request` (a map merged into `ctx` after the
  drop: the edge's `geo` and `request` facts), `loaded` (`{version, %Eval.Loaded{}}` to evaluate instead of the
  snapshot, e.g. a previewed change), `explain` (a key: return `{:ok, version, {result, steps}}` of
  `Ket.Flags.Eval.explain/4` for that one flag instead), `hook` (05 §4.4 step 9: `Ket.Flags.Eval`'s `:hook` function,
  `Ket.Scripts.FlagHook.fun/2`; without it no `flags.evaluate:<key>` hook runs), `fill` (false: never read the User
  Store or the shard profile below; script dispatch's branch routing, 03 §21.7, which must stay in microseconds).

  Identity (01 §4.7): an untrusted (pk) caller is verified when its user token's `sub` is `ctx.user.appId`, or when the env
  opted out of `require_verified_identity`; an unverified one gets `UNVERIFIED` for `server`-locality flags. When a
  requested flag is `server` locality and the caller is verified (sk always is), `user.id` (the derived `usr_` of
  `appId`, else `anonymousId`), `user.kv` (the whole User Store entry map: `$flags.<key>` overrides, `user.kv.*`
  rules), `user.offers` (the unredeemed `$offer.` grants, key => value), and from the shard's cached eval
  profile (`Ket.Shard.user_profile/3`, 5 ms; a miss leaves request props
  alone) `props` the request lacks, `counts`, `firstSeen`, `lastSeen` and `cohorts` are filled. `user.id` is always
  set for an untrusted caller and set when missing for a trusted one.
  """
  @spec evaluate_all(String.t(), map(), keyword()) ::
          {:ok, integer(), %{String.t() => Eval.Result.t()} | {Eval.Result.t(), [map()]}}
          | {:error, Error.t()}
  def evaluate_all(env_id, ctx, opts \\ []) do
    with {:ok, version, index, source} <- source(env_id, opts) do
      client_only? = opts[:client_only] == true
      pk? = not Keyword.get(opts, :trusted, not client_only?)
      keys = if opts[:explain], do: [opts[:explain]], else: opts[:keys]
      keys = visible(index, keys, client_only?)
      l = %Eval.Loaded{flags: flags(source, keys), version: version}
      ctx = context(env_id, index, keys, ctx, opts, pk?)

      eval_opts = [
        keys: keys,
        now: opts[:now],
        unverified: not ctx.verified,
        hook: proven_hook(opts[:hook], ctx.proven)
      ]

      case opts[:explain] do
        nil -> {:ok, version, Eval.evaluate_all(l, ctx.ctx, eval_opts)}
        key -> {:ok, version, Eval.explain(l, key, ctx.ctx, eval_opts)}
      end
    end
  end

  # {version, index, flag source}: the snapshot rows, or a caller's own loaded payload
  defp source(env_id, opts) do
    case opts[:loaded] do
      {version, %Eval.Loaded{flags: flags}} ->
        {:ok, version, Map.new(flags, fn {k, f} -> {k, index_entry(f)} end), {:map, flags}}

      nil ->
        with {:ok, {_, version, index, _}} <- fetch(env_id),
             do: {:ok, version, index, {:ets, env_id}}
    end
  end

  defp visible(index, keys, client_only?) do
    (keys || Map.keys(index))
    |> Enum.uniq()
    |> Enum.filter(fn k ->
      case index do
        %{^k => {client_visible, _}} -> not client_only? or client_visible
        _ -> false
      end
    end)
  end

  # the visible requested flags and, transitively, their prerequisites (never the env's other flags)
  defp flags({:map, flags}, keys), do: closure(keys, %{}, &Map.get(flags, &1))
  defp flags({:ets, env_id}, keys), do: closure(keys, %{}, &one(env_id, &1))

  defp closure([], acc, _get), do: acc
  defp closure([k | rest], acc, get) when is_map_key(acc, k), do: closure(rest, acc, get)

  defp closure([k | rest], acc, get) do
    case get.(k) do
      nil ->
        closure(rest, acc, get)

      f ->
        closure(Enum.map(Map.get(f, :prereq, []), &elem(&1, 0)) ++ rest, Map.put(acc, k, f), get)
    end
  end

  defp one(env_id, key) do
    case :ets.lookup(@flags, {env_id, key}) do
      [{_, f}] -> f
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp all(env_id) do
    @flags
    |> :ets.select([{{{env_id, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  defp index_entry(f), do: {Map.get(f, :client_visible, false), Map.get(f, :server, false)}

  @doc """
  The evaluation context of `ctx` for targeting outside flags (surveys, 06 §3.5), built as for a `server`-locality
  flag: `%{ctx, verified, proven}`. Opts as `evaluate_all/3`: `trusted` (default false), `user_token`, `request`,
  `fill`.
  """
  @spec context(String.t(), map(), keyword()) :: %{
          ctx: map(),
          verified: boolean(),
          proven: boolean()
        }
  def context(env_id, ctx, opts) do
    # one pseudo flag of server locality, so a verified caller's user data is filled
    context(
      env_id,
      %{"" => {false, true}},
      [""],
      ctx,
      opts,
      not Keyword.get(opts, :trusted, false)
    )
  end

  defp context(env_id, index, keys, ctx, opts, pk?) do
    {ctx, user} = split(ctx, pk?)
    app = str(user["appId"])
    usr = usr(env_id, app, str(user["anonymousId"]))
    user = if pk?, do: Map.put(user, "id", usr), else: Map.put_new(user, "id", usr)

    # proven: sk or a valid user token; verified also admits the require_verified_identity opt-out (claimed identity)
    proven = not pk? or token?(env_id, app, opts[:user_token])
    verified = proven or not Keys.require_verified_identity?(env_id)
    server? = Enum.any?(keys, &match?({_, true}, index[&1]))
    fill? = server? and verified and is_binary(user["id"]) and opts[:fill] != false
    user = if fill?, do: fill(env_id, user), else: user

    %{
      ctx: ctx |> facts(opts[:request] || %{}, pk?) |> Map.put("user", user),
      verified: verified,
      proven: proven
    }
  end

  # the step 9 hook gets whether the identity is proven (03 §7 `HookUser.verified`) as the private ctx key `$proven`
  defp proven_hook(fun, proven) when is_function(fun, 3),
    do: fn f, r, ctx -> fun.(f, r, Map.put(ctx, "$proven", proven)) end

  defp proven_hook(fun, _proven), do: fun

  # {ctx, user}; an untrusted caller's server-only fields are dropped
  defp split(ctx, pk?) do
    user = if is_map(ctx["user"]), do: ctx["user"], else: %{}

    if pk?,
      do: {Map.drop(ctx, ~w(geo request)), Map.drop(user, @server_user)},
      else: {ctx, user}
  end

  # the edge's facts win over an untrusted context and fill in for a trusted one
  defp facts(ctx, req, true), do: Map.merge(ctx, req)
  defp facts(ctx, req, false), do: Map.merge(req, ctx)

  defp token?(env_id, app, token),
    do:
      is_binary(app) and is_binary(token) and Keys.verify_user_token(env_id, token) == {:ok, app}

  defp usr(env_id, app, _) when is_binary(app), do: ID.derive_user(env_id, :app_user, app)
  defp usr(env_id, nil, anon) when is_binary(anon), do: ID.derive_user(env_id, :anonymous, anon)
  defp usr(_, _, _), do: nil

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil

  # a failed read is no data: the rules needing it do not match
  defp fill(env_id, user) do
    kv =
      case UserKV.list(env_id, user["id"]) do
        {:ok, entries} -> Map.new(entries, &{&1.key, &1.value})
        _ -> %{}
      end

    p =
      case Shard.user_profile(env_id, user["id"], timeout: @profile_ms) do
        {:ok, %{} = p} -> p
        _ -> %{}
      end

    user
    |> Map.put("kv", Map.merge(kv, map(user["kv"])))
    |> Map.put("props", Map.merge(map(Map.get(p, :props)), map(user["props"])))
    |> put_new("counts", Map.get(p, :event_counts))
    |> put_new("firstSeen", Map.get(p, :first_seen))
    |> put_new("lastSeen", Map.get(p, :last_seen))
    |> put_new("cohorts", Map.get(p, :cohorts))
    |> put_new("offers", offers(kv))
  end

  # `user.offers`: the unredeemed `$offer.<key>` grants as key => value (the User Store drops expired ones)
  defp offers(kv) do
    for {"$offer." <> k, %{"value" => v} = g} <- kv,
        is_nil(g["redeemedAt"]),
        into: %{},
        do: {k, v}
  end

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp put_new(m, _k, nil), do: m
  defp put_new(m, k, v), do: Map.put_new(m, k, v)

  @doc """
  Compiles the env's current flags into a `%Eval.Loaded{}` without touching the snapshot (inside a transaction it
  sees that transaction's writes: `Ket.Flags.Store.preview/2`). `{:ok, config_version, loaded}`.
  """
  @spec compile(String.t()) :: {:ok, integer(), Eval.Loaded.t()} | {:error, Error.t()}
  def compile(env_id) do
    with {:ok, {_, version, loaded, _}} <- build(env_id), do: {:ok, version, loaded}
  end

  @doc false
  # tests: installs a built row `{env_id, version, %Eval.Loaded{}, sdk}` as a reload would
  def install(built), do: GenServer.call(__MODULE__, {:put, built}, @call_ms)

  @doc "Runs one anti-entropy pass now; returns the envs it reloaded."
  @spec recheck() :: [String.t()]
  def recheck, do: GenServer.call(__MODULE__, :recheck, 60_000)

  # --- rows ---

  defp fetch(env_id) do
    case lookup(env_id) do
      [row] ->
        {:ok, row}

      # built in the caller (its DB connection), written by this process, which serializes writes; single-flight
      # per env on this node, so a cold start runs one build, not one per request
      [] ->
        :global.trans({{__MODULE__, env_id}, self()}, fn -> cold(env_id) end, [node()])
    end
  end

  defp cold(env_id) do
    case lookup(env_id) do
      [row] ->
        {:ok, row}

      [] ->
        with :ok <- GenServer.call(__MODULE__, {:watch, env_id}, @call_ms),
             {:ok, built} <- build(env_id),
             do: {:ok, GenServer.call(__MODULE__, {:put, built}, @call_ms)}
    end
  end

  defp lookup(env_id) do
    :ets.lookup(@table, env_id)
  rescue
    ArgumentError -> []
  end

  # the version is read before the rows: a change committed in between is newer than the row says, and its
  # broadcast reloads it
  defp build(env_id) do
    case Tenancy.get_environment(env_id) do
      nil ->
        {:error, Error.new(:not_found, "environment not found")}

      env ->
        rows = Store.list_for_payload(env_id)
        opts = [env: env_id, version: env.config_version]
        server = Payload.build(rows, [server: true] ++ opts)
        sdk = Payload.build(rows, opts)

        {:ok,
         {env_id, env.config_version, Eval.load(server.payload),
          %{
            version: env.config_version,
            etag: sdk.etag,
            payload: sdk.payload,
            gzip: :zlib.gzip(Jason.encode!(sdk.payload))
          }}}
    end
  end

  # writes a built env unless a newer one is in; returns the stored env row
  defp put({env_id, version, %Eval.Loaded{flags: flags}, sdk}) do
    case lookup(env_id) do
      [{_, current, _, _} = row] when current > version ->
        row

      old ->
        old_keys = for [{_, _, old_index, _}] <- [old], k <- Map.keys(old_index), do: k
        old_refs = MapSet.new(for k <- old_keys, ref <- refs(one(env_id, k)), do: ref)
        flags = Map.new(flags, fn {k, f} -> {k, store_sets(env_id, f)} end)
        for {k, f} <- flags, do: :ets.insert(@flags, {{env_id, k}, f})
        row = {env_id, version, Map.new(flags, fn {k, f} -> {k, index_entry(f)} end), sdk}
        :ets.insert(@table, row)
        for k <- old_keys, not is_map_key(flags, k), do: :ets.delete(@flags, {env_id, k})
        live = MapSet.new(for {_, f} <- flags, ref <- refs(f), do: ref)

        for ref <- MapSet.difference(old_refs, live),
            do: :ets.select_delete(@sets, [{{{ref, :_}}, [], [true]}])

        row
    end
  end

  # moves the flag's target sets into @sets (a set already there under its digest is not written again)
  defp store_sets(env_id, %{targets: targets} = f) do
    %{f | targets: Enum.map(targets, fn {v, set} -> {v, store_set(env_id, set)} end)}
  end

  defp store_sets(_env_id, f), do: f

  defp store_set(env_id, %MapSet{} = set) do
    ids = Enum.sort(set)
    ref = {env_id, :crypto.hash(:sha256, :erlang.term_to_binary(ids))}

    # one insert of a list is atomic: a reader sees the whole set or none of it
    if not :ets.member(@sets, {ref, 0}),
      do: :ets.insert(@sets, [{{ref, 0}} | Enum.map(ids, &{{ref, &1}})])

    {:ets, @sets, ref}
  end

  defp store_set(_env_id, stored), do: stored

  defp refs(nil), do: []
  defp refs(f), do: for({_, {:ets, @sets, ref}} <- Map.get(f, :targets, []), do: ref)

  defp drop(env_id) do
    :ets.delete(@table, env_id)
    :ets.match_delete(@flags, {{env_id, :_}, :_})
    :ets.select_delete(@sets, [{{{{env_id, :_}, :_}}, [], [true]}])
  end

  # --- server ---

  @impl true
  def init(_) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    :ets.new(@flags, [:ordered_set, :public, :named_table, read_concurrency: true])
    :ets.new(@sets, [:ordered_set, :public, :named_table, read_concurrency: true])
    schedule_recheck()
    {:ok, %{watched: MapSet.new(), timers: %{}}}
  end

  @impl true
  def handle_call({:watch, env_id}, _from, s), do: {:reply, :ok, watch(s, env_id)}

  def handle_call({:put, built}, _from, s), do: {:reply, put(built), s}

  def handle_call(:recheck, _from, s), do: {:reply, do_recheck(), s}

  @impl true
  def handle_info({:changed, env_id, version}, s) do
    cond do
      Map.has_key?(s.timers, env_id) ->
        {:noreply, s}

      match?([{_, v, _, _}] when v >= version, lookup(env_id)) ->
        {:noreply, s}

      true ->
        ref = Process.send_after(self(), {:reload, env_id}, @debounce_ms)
        {:noreply, put_in(s.timers[env_id], ref)}
    end
  end

  def handle_info({:toggled, env_id, key, enabled, fv, version}, s) do
    with false <- Map.has_key?(s.timers, env_id),
         [{_, v, index, sdk}] when v == version - 1 <- lookup(env_id),
         %{fv: old_fv} = f when old_fv == fv - 1 <- one(env_id, key) do
      :ets.insert(@flags, {{env_id, key}, %{f | fv: fv} |> patch_enabled(enabled)})
      :ets.insert(@table, {env_id, version, index, patch_sdk(sdk, key, enabled, fv, version)})
      announce(env_id, version)
    end

    {:noreply, s}
  end

  def handle_info({:reload, env_id}, s) do
    reload(env_id)
    {:noreply, %{s | timers: Map.delete(s.timers, env_id)}}
  end

  def handle_info(:recheck_tick, s) do
    do_recheck()
    schedule_recheck()
    {:noreply, s}
  end

  # a stub (server locality in the SDK form) has no `enabled`
  defp patch_enabled(%{stub: false} = f, enabled), do: %{f | enabled: enabled}
  defp patch_enabled(f, _enabled), do: f

  defp patch_sdk(sdk, key, enabled, fv, version) do
    flags =
      for f <- sdk.payload["flags"] do
        cond do
          f["key"] != key -> f
          Map.has_key?(f, "enabled") -> %{f | "fv" => fv, "enabled" => enabled}
          true -> %{f | "fv" => fv}
        end
      end

    body = %{Map.delete(sdk.payload, "generatedAt") | "flags" => flags, "version" => version}
    payload = Map.put(body, "generatedAt", System.os_time(:millisecond))

    %{
      version: version,
      etag: Payload.etag(body),
      payload: payload,
      gzip: :zlib.gzip(Jason.encode!(payload))
    }
  end

  defp reload(env_id) do
    case build(env_id) do
      {:ok, built} ->
        {_, version, _, _} = put(built)
        announce(env_id, version)

      {:error, _} ->
        drop(env_id)
    end
  rescue
    e -> Logger.warning("flag snapshot reload of #{env_id} failed: #{Exception.message(e)}")
  end

  defp announce(env_id, version),
    do:
      Phoenix.PubSub.local_broadcast(
        Ket.PubSub,
        topic(env_id),
        {:flags_snapshot, env_id, version}
      )

  defp do_recheck do
    rows = :ets.select(@table, [{{:"$1", :"$2", :_, :_}, [], [{{:"$1", :"$2"}}]}])

    for {env_id, version} <- rows, stale?(env_id, version) do
      reload(env_id)
      env_id
    end
  end

  defp stale?(env_id, version) do
    case Tenancy.get_environment(env_id) do
      nil -> true
      env -> env.config_version > version
    end
  rescue
    e ->
      Logger.warning("flag snapshot recheck of #{env_id} failed: #{Exception.message(e)}")
      false
  end

  defp schedule_recheck do
    case Keyword.get(Application.get_env(:ket, __MODULE__, []), :recheck_ms, @recheck_ms) do
      :infinity -> :ok
      ms -> Process.send_after(self(), :recheck_tick, ms)
    end
  end

  defp watch(s, env_id) do
    if MapSet.member?(s.watched, env_id) do
      s
    else
      relay(env_id)
      %{s | watched: MapSet.put(s.watched, env_id)}
    end
  end

  # `{:cfg_changed, kind, version}` names no env, so each env's subscription is its own small process
  defp relay(env_id) do
    parent = self()
    ref = make_ref()

    pid =
      spawn_link(fn ->
        :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Store.topic(env_id))
        send(parent, {ref, :subscribed})
        relay_loop(parent, env_id)
      end)

    receive do
      {^ref, :subscribed} -> pid
    end
  end

  defp relay_loop(parent, env_id) do
    receive do
      {:cfg_changed, :flags, version} -> send(parent, {:changed, env_id, version})
      {:flag_toggled, ^env_id, k, e, fv, v} -> send(parent, {:toggled, env_id, k, e, fv, v})
      _ -> :ok
    end

    relay_loop(parent, env_id)
  end
end
