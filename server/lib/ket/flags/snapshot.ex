defmodule Ket.Flags.Snapshot do
  @moduledoc """
  Per-node flag snapshot of every environment in use (05 §6.1): the server-form payload loaded for remote
  evaluation (`Ket.Flags.Eval.load/1`) and the pre-rendered SDK payload (`/f/v1/rules`) with its etag and gzip.

  ETS `:ket_flags_snapshot`, one row per env: `{env_id, config_version, %Eval.Loaded{}, sdk}`. A miss loads in
  the caller (the env's `cfg:` subscription is taken first, so no change between the read and the subscription is
  missed). A `{:cfg_changed, :flags, _}` on `"cfg:" <> env_id` reloads the env after a 10 ms debounce (01 §5.5) in
  this process, then broadcasts `{:flags_snapshot, env_id, version}` node-locally on `"flags_snapshot:" <> env_id`.
  A row is never replaced by an older version.

  Simplified against §6.1: one row per env instead of `:ket_cfg` + one row per flag + `:ket_flag_sets` (an
  evaluation copies the env's compiled flags out of ETS); every change recompiles the env (no toggle-only patch);
  no `Ket.Cache.Snapshot` behaviour (it does not exist yet). Property cohorts (`segments`) are not loaded: no cohort
  store exists yet, so `seg` rules never match.
  shortcut: no anti-entropy reload, so a broadcast lost in a netsplit leaves the env stale until its next change;
  add a periodic version check once `Ket.Cache.Snapshot` exists.
  """
  use GenServer
  require Logger

  alias Ket.{Error, ID, Keys, Shard, Tenancy, UserKV}
  alias Ket.Flags.{Eval, Payload, Store}

  @table :ket_flags_snapshot
  @debounce_ms 10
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
    with {:ok, {_, version, loaded, _}} <- fetch(env_id), do: {:ok, version, loaded}
  end

  @doc """
  Evaluates the env's flags for `ctx` (05 §4.4 steps 1-8; the SDK context of §6.2, string keys).

  Opts: `client_only` (only `client_visible` flags), `trusted` (default `not client_only`: an sk caller or Ket
  itself; false for a pk caller: the server-only context fields `user.id`, `user.kv`, `user.counts`,
  `user.profile`, `user.cohorts`, `user.firstSeen`, `user.lastSeen`, `geo` and `request` are dropped from `ctx` and
  the identity rule below applies), `user_token` (the `ket-user-token` of a pk caller), `keys` (nil = all; unknown or
  invisible keys are left out of the result), `now` (epoch ms), `request` (a map merged into `ctx` after the
  drop: the edge's `geo` and `request` facts).

  Identity (01 §4.7): an untrusted (pk) caller is verified when its user token's `sub` is `ctx.user.appId`, or when the env
  opted out of `require_verified_identity`; an unverified one gets `UNVERIFIED` for `server`-locality flags. When a
  requested flag is `server` locality and the caller is verified (sk always is), `user.id` (the derived `usr_` of
  `appId`, else `anonymousId`), `user.kv` (the whole User Store entry map: `$flags.<key>` overrides, `user.kv.*`
  rules), and from the shard's cached eval profile (`Ket.Shard.user_profile/3`, 5 ms; a miss leaves request props
  alone) `props` the request lacks, `counts`, `firstSeen`, `lastSeen` and `cohorts` are filled. `user.id` is always
  set for an untrusted caller and set when missing for a trusted one.
  """
  @spec evaluate_all(String.t(), map(), keyword()) ::
          {:ok, integer(), %{String.t() => Eval.Result.t()}} | {:error, Error.t()}
  def evaluate_all(env_id, ctx, opts \\ []) do
    with {:ok, version, l} <- loaded(env_id) do
      client_only? = opts[:client_only] == true
      pk? = not Keyword.get(opts, :trusted, not client_only?)
      keys = visible(l, opts[:keys], client_only?)
      ctx = context(env_id, l, keys, ctx, opts, pk?)

      results =
        Eval.evaluate_all(l, ctx.ctx, keys: keys, now: opts[:now], unverified: not ctx.verified)

      {:ok, version, results}
    end
  end

  defp visible(l, keys, client_only?) do
    (keys || Map.keys(l.flags))
    |> Enum.uniq()
    |> Enum.filter(fn k ->
      match?(%{}, l.flags[k]) and (not client_only? or l.flags[k].client_visible)
    end)
  end

  defp context(env_id, l, keys, ctx, opts, pk?) do
    {ctx, user} = split(ctx, pk?)
    app = str(user["appId"])
    usr = usr(env_id, app, str(user["anonymousId"]))
    user = if pk?, do: Map.put(user, "id", usr), else: Map.put_new(user, "id", usr)
    verified = not pk? or verified?(env_id, app, opts[:user_token])
    server? = Enum.any?(keys, &l.flags[&1][:server])
    user = if server? and verified and is_binary(user["id"]), do: fill(env_id, user), else: user
    %{ctx: ctx |> facts(opts[:request] || %{}, pk?) |> Map.put("user", user), verified: verified}
  end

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

  defp verified?(env_id, app, token) do
    not Keys.require_verified_identity?(env_id) or
      (is_binary(app) and is_binary(token) and Keys.verify_user_token(env_id, token) == {:ok, app})
  end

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
  end

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp put_new(m, _k, nil), do: m
  defp put_new(m, k, v), do: Map.put_new(m, k, v)

  # --- rows ---

  defp fetch(env_id) do
    case lookup(env_id) do
      [row] ->
        {:ok, row}

      [] ->
        with :ok <- GenServer.call(__MODULE__, {:watch, env_id}),
             {:ok, row} <- build(env_id) do
          put(row)
          {:ok, row}
        end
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

  # insert, or replace a row whose version is not newer (atomic)
  defp put({env_id, version, loaded, sdk} = row) do
    unless :ets.insert_new(@table, row) do
      :ets.select_replace(@table, [
        {{env_id, :"$1", :_, :_}, [{:"=<", :"$1", version}],
         [{{{:const, env_id}, version, {:const, loaded}, {:const, sdk}}}]}
      ])
    end

    :ok
  end

  # --- server ---

  @impl true
  def init(_) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    {:ok, %{watched: MapSet.new(), timers: %{}}}
  end

  @impl true
  def handle_call({:watch, env_id}, _from, s) do
    if MapSet.member?(s.watched, env_id) do
      {:reply, :ok, s}
    else
      relay(env_id)
      {:reply, :ok, %{s | watched: MapSet.put(s.watched, env_id)}}
    end
  end

  @impl true
  def handle_info({:changed, env_id}, s) do
    if Map.has_key?(s.timers, env_id) do
      {:noreply, s}
    else
      ref = Process.send_after(self(), {:reload, env_id}, @debounce_ms)
      {:noreply, put_in(s.timers[env_id], ref)}
    end
  end

  def handle_info({:reload, env_id}, s) do
    reload(env_id)
    {:noreply, %{s | timers: Map.delete(s.timers, env_id)}}
  end

  defp reload(env_id) do
    case build(env_id) do
      {:ok, {_, version, _, _} = row} ->
        put(row)

        Phoenix.PubSub.local_broadcast(
          Ket.PubSub,
          topic(env_id),
          {:flags_snapshot, env_id, version}
        )

      {:error, _} ->
        :ets.delete(@table, env_id)
    end
  rescue
    e -> Logger.warning("flag snapshot reload of #{env_id} failed: #{Exception.message(e)}")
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
      {:cfg_changed, :flags, _version} -> send(parent, {:changed, env_id})
      _ -> :ok
    end

    relay_loop(parent, env_id)
  end
end
