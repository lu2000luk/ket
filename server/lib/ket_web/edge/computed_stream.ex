defmodule KetWeb.Edge.ComputedStream do
  @moduledoc """
  Computed value push (02 §11.3, OD-43): the subscription state shared by the SSE stream (here) and the WebSocket
  (`KetWeb.Edge.ComputedSocket`), one process per connection.

  `GET /c/v1/stream?keys=a,b[&user=<app_user_id>]` (`authorization: Bearer ket_pk_…|ket_sk_…`, optional
  `ket-user-token`) answers `text/event-stream`:

      retry: 2000

      id: 7
      event: value
      data: {"key":"a","user":null,"value":…,"version":7,"updated_at":"…","expires_at":null}

      : ping

  - On connect (and so on every reconnect, `Last-Event-ID` or not) the current value of every subscribed key comes
    first; a key with no value has `"value": null, "version": null`. A client never needs replay history: it gets
    the latest versions only. A delete is a `value` event with `"value": null` and the new version; an expiry is
    noticed at the next heartbeat and sent as `"value": null` with the expired value's version. A key with
    `computed.compute` handlers whose value is missing at subscribe or has expired is computed in the background
    (`KetWeb.Edge.Compute.refresh/3`); its write-through arrives as an ordinary `value` push.
  - Access follows `Ket.Computed.Auth` at subscribe (a failed check fails the whole request, like a list read) and
    again on every push and heartbeat; the check runs before the value is read. A key a pk may not read (`secret`)
    reads like an undefined key (`"value": null`) and is never pushed, so key names do not leak. A pk subscribing to
    user-scoped keys needs a `ket-user-token` whose `sub` is that user, whatever the visibility. When a check fails later (token expired, visibility changed, key revoked) the
    stream sends `event: error` (`{"code","message","key","user"}`, `code` `token_expired` when the token stopped
    verifying) and ends.
  - Pushes per connection are coalesced to at most one per #{250} ms; the queue is the set of changed keys (at most
    #{100} per connection, latest version wins). Changes reach only the connections subscribed to that `(key, user)`
    (`KetWeb.Edge.ComputedSubscriptions`); a connection whose mailbox passes `max_queue` messages is closed.
  - Limits: #{100} `(key, user)` pairs per connection, #{20} connections per IP (IPv6: per /64) per pk key
    (`429 rate_limited`), #{50_000} per env (`503 unavailable`), counted exactly per node. Heartbeat (SSE comment,
    WebSocket ping) every 25 s.

  Config `config :ket, #{inspect(__MODULE__)}`: `heartbeat_ms`, `coalesce_ms`, `idle_ms`, `auth_timeout_ms`,
  `max_per_ip`, `env_max`, `max_queue`, `frame_rate` and `frame_burst` (WebSocket frames per second and burst).
  Telemetry: `[:ket, :computed, :stream, :start | :stop | :push | :rejected]`, metadata `transport` (`:sse` | `:ws`),
  `env_id`, `pid` (`:stop` adds `duration` in native units, `:push` `count`, `:rejected` `reason`, which is
  `:slow_consumer` without `transport` for a closed slow connection).

  Shortcut: the caps are counted per node, not cluster-wide; add a cluster count when the F4b/C3 budgets need it.
  """
  import Plug.Conn

  alias Ket.{Computed, Error, Keys}
  alias Ket.Computed.Auth
  alias KetWeb.Edge.Compute
  alias KetWeb.Edge.ComputedSubscriptions, as: Subscriptions
  alias KetWeb.Problem

  @max_pairs 100
  # flushes that re-read a value older than its notification (a lagging node cache) before giving up on it
  @stale_retries 4
  @registry __MODULE__
  @defaults [
    heartbeat_ms: 25_000,
    coalesce_ms: 250,
    idle_ms: 90_000,
    auth_timeout_ms: 10_000,
    max_per_ip: 20,
    env_max: 50_000,
    max_queue: 1_000,
    frame_rate: 10,
    frame_burst: 20
  ]

  # subs: %{{key, usr_ | nil} => {{key, app_user_id | nil}, last sent version, expires_at | nil}};
  # dirty: %{same id => notified version}
  defstruct [:auth, subs: %{}, dirty: %{}, timer: nil, flushed_at: nil, retries: 0]

  @type pair :: {String.t(), String.t() | nil}

  @doc """
  The registry of subscribed pairs (`{env_id, key, usr_ | nil}`, duplicate keys) and the per-node
  `KetWeb.Edge.ComputedSubscriptions`; started per node by `Ket.Application`.
  """
  def child_spec(_) do
    children = [Registry.child_spec(keys: :duplicate, name: @registry), Subscriptions]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  @doc false
  def config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  # --- connection admission ------------------------------------------------------------------------------------

  @doc "Admits the calling process's connection of `auth` from `ip` under the caps."
  @spec admit(map(), String.t(), :sse | :ws) :: :ok | {:error, Error.t()}
  def admit(auth, ip, transport) do
    case Subscriptions.admit(auth, ip) do
      :ok ->
        :telemetry.execute([:ket, :computed, :stream, :start], %{count: 1}, meta(auth, transport))
        :ok

      {:error, e} ->
        :telemetry.execute(
          [:ket, :computed, :stream, :rejected],
          %{count: 1},
          Map.put(meta(auth, transport), :reason, e.code)
        )

        {:error, e}
    end
  end

  @doc "Undoes `admit/3` (the process may serve further requests on a keep-alive connection)."
  def release(auth, transport, started) do
    Subscriptions.release()
    for k <- Enum.uniq(Registry.keys(@registry, self())), do: Registry.unregister(@registry, k)

    :telemetry.execute(
      [:ket, :computed, :stream, :stop],
      %{duration: System.monotonic_time() - started},
      meta(auth, transport)
    )
  end

  defp meta(auth, transport), do: %{transport: transport, env_id: auth.env_id, pid: self()}

  # --- subscription state --------------------------------------------------------------------------------------

  @doc "An empty subscription state for `auth` (`%{kind, env_id, key_id, token, user_token}`)."
  def new(auth), do: %__MODULE__{auth: auth}

  @doc """
  Subscribes `pairs` and returns the current value payload of each. Fails as a whole (nothing subscribed) when a pair
  is invalid, not readable, or the connection would exceed #{@max_pairs} pairs.
  """
  @spec subscribe(%__MODULE__{}, [pair()]) ::
          {:ok, %__MODULE__{}, [map()]} | {:error, Error.t()}
  def subscribe(%__MODULE__{} = s, pairs) do
    # validated before anything hashes the (untrusted, possibly huge) user ids
    if pairs == [] or length(pairs) > @max_pairs or not Enum.all?(pairs, &valid?/1) do
      {:error, invalid("keys must be 1..#{@max_pairs} computed keys and user an app user id")}
    else
      pairs = Enum.uniq(pairs)

      if map_size(Map.merge(s.subs, Map.new(pairs, &{id(s.auth, &1), &1}))) > @max_pairs,
        do: {:error, invalid("at most #{@max_pairs} (key, user) subscriptions per connection")},
        else: read_and_add(s, pairs)
    end
  end

  defp read_and_add(s, pairs) do
    results = Enum.map(pairs, &{&1, fetch(s.auth, &1)})
    refresh(s.auth, results)
    results |> Enum.map(fn {pair, r} -> {pair, visible(r)} end) |> add(s)
  end

  defp add(results, s) do
    case Enum.find(results, &match?({_, {:error, _}}, &1)) do
      {_, error} ->
        error

      nil ->
        subs = Enum.reduce(results, s.subs, &add_sub(s, &1, &2))

        {:ok, %{s | subs: subs, flushed_at: now()},
         for({pair, {:ok, e}} <- results, do: payload(pair, e))}
    end
  end

  # a readable pair without a value whose key has compute handlers: compute it now; the write-through is pushed
  defp refresh(a, results) do
    for {{key, user}, {:ok, nil}} <- results, do: Compute.refresh(a.env_id, key, user)
    :ok
  end

  defp visible(:hidden), do: {:ok, nil}
  defp visible(result), do: result

  defp add_sub(s, {pair, {:ok, e}}, subs) do
    id = id(s.auth, pair)
    if not Map.has_key?(subs, id), do: Registry.register(@registry, reg(s, id), nil)
    Map.put(subs, id, sub(pair, e, 0))
  end

  defp sub(pair, e, version), do: {pair, (e && e.version) || version, e && e.expires_at}

  @doc "Drops `pairs` from the subscriptions."
  def unsubscribe(%__MODULE__{} = s, pairs),
    do: pairs |> Enum.filter(&valid?/1) |> Enum.reduce(s, &drop(&2, id(&2.auth, &1)))

  defp drop(s, id) do
    if Map.has_key?(s.subs, id), do: Registry.unregister(@registry, reg(s, id))
    %{s | subs: Map.delete(s.subs, id), dirty: Map.delete(s.dirty, id)}
  end

  defp reg(s, {key, usr}), do: {s.auth.env_id, key, usr}

  @doc """
  Replaces the key and user token of the connection (a WebSocket re-`auth`, same env): admits it again under the caps
  of the new key, then re-checks every pair at once (like a heartbeat, see `recheck/1`).
  """
  def reauth(%__MODULE__{} = s, auth, ip) do
    with :ok <- Subscriptions.admit(auth, ip) do
      case recheck(%{s | auth: auth}) do
        {:close, err} -> {:error, Error.new(err.code, err.message)}
        {s, out} -> {:ok, s, out}
      end
    end
  end

  @doc "Whether no pair is subscribed."
  def empty?(%__MODULE__{subs: subs}), do: subs == %{}

  @doc "Notes a `{:computed_changed, msg}`; schedules a `:ket_cmp_flush` message to the calling process."
  def changed(%__MODULE__{} = s, %{key: key, user_id: user, version: v}) do
    case s.subs do
      %{{^key, ^user} => {_, last, _}} when v > last ->
        schedule(%{s | dirty: Map.update(s.dirty, {key, user}, v, &max(&1, v))})

      _ ->
        s
    end
  end

  defp schedule(%{timer: nil} = s) do
    delay = max(0, s.flushed_at + config(:coalesce_ms) - now())
    %{s | timer: timer(:ket_cmp_flush, delay)}
  end

  defp schedule(s), do: s

  @doc """
  Reads every changed pair (checking access again) and returns `{state, outputs}`: `{:value, payload}` for a newer
  version, `{:error, error_json}` for a pair that is no longer readable (it is dropped). A pair read at an older
  version than notified (this node's cache has not applied the write yet) stays queued for the next flush.
  """
  def flush(%__MODULE__{} = s) do
    {s, out, stale} =
      Enum.reduce(s.dirty, {s, [], %{}}, fn {id, v}, {s, out, stale} ->
        case s.subs do
          %{^id => {pair, last, _}} -> push(s, id, pair, last, v, out, stale)
          _ -> {s, out, stale}
        end
      end)

    out = Enum.reverse(out)
    pushes = Enum.count(out, &match?({:value, _}, &1))

    if pushes > 0,
      do:
        :telemetry.execute([:ket, :computed, :stream, :push], %{count: pushes}, %{
          env_id: s.auth.env_id,
          pid: self()
        })

    retries = s.retries
    s = %{s | dirty: %{}, timer: nil, flushed_at: now(), retries: 0}

    if stale != %{} and retries < @stale_retries,
      do: {schedule(%{s | dirty: stale, retries: retries + 1}), out},
      else: {s, out}
  end

  defp push(s, id, pair, last, v, out, stale) do
    case fetch(s.auth, pair) do
      {:ok, %{version: version}} when version < v ->
        {s, out, Map.put(stale, id, v)}

      {:ok, e} ->
        # a missing entry is a delete or an expiry: the message's version is the newest
        version = if e, do: e.version, else: v

        if version > last,
          do:
            {%{s | subs: Map.put(s.subs, id, sub(pair, e, version))},
             [{:value, payload(pair, e, version)} | out], stale},
          else: {s, out, stale}

      :hidden ->
        {s, out, stale}

      {:error, e} ->
        {drop(s, id), [{:error, error_json(s.auth, e, pair)} | out], stale}
    end
  end

  @doc """
  The heartbeat check: `{:close, error_json}` when the key no longer authenticates, else `{state, outputs}`:
  `{:error, error_json}` for each pair whose access check now fails (an expired `ket-user-token`; it is dropped) and
  `{:value, payload}` for each value that has expired since it was sent.
  """
  def recheck(%__MODULE__{auth: a} = s) do
    case Keys.authenticate_public(a.token, a[:ip]) do
      {:ok, %{env_id: env}} when env == a.env_id ->
        now = DateTime.utc_now()
        {s, out} = Enum.reduce(s.subs, {s, []}, &recheck_pair(a, &1, &2, now))
        {s, Enum.reverse(out)}

      _ ->
        {:close, %{code: :unauthenticated, message: "the key is no longer valid"}}
    end
  end

  defp recheck_pair(a, {id, {pair, last, %DateTime{} = exp}}, {s, out}, now) do
    if DateTime.after?(exp, now) do
      recheck_pair(a, {id, {pair, last, nil}}, {s, out}, now)
    else
      case fetch(a, pair) do
        {:ok, e} when e == nil or e.version <= last ->
          refresh(a, [{pair, {:ok, e}}])

          {%{s | subs: Map.put(s.subs, id, sub(pair, e, last))},
           [{:value, payload(pair, e, last)} | out]}

        {:ok, e} ->
          {%{s | subs: Map.put(s.subs, id, sub(pair, e, last))},
           [{:value, payload(pair, e)} | out]}

        :hidden ->
          {%{s | subs: Map.put(s.subs, id, {pair, last, nil})}, out}

        {:error, e} ->
          {drop(s, id), [{:error, error_json(a, e, pair)} | out]}
      end
    end
  end

  defp recheck_pair(a, {id, {{key, _} = pair, _, _}}, {s, out}, _now) do
    case authorize(a, pair, Computed.definition(a.env_id, key)) do
      :ok -> {s, out}
      {:error, %Error{code: :forbidden}} when a.kind == :pk -> {s, out}
      {:error, e} -> {drop(s, id), [{:error, error_json(a, e, pair)} | out]}
    end
  end

  # --- access and reads ----------------------------------------------------------------------------------------

  # the definition and the access check come first: a denied read never loads the value. A key a pk may not read
  # (`secret`) is `:hidden`: it reads as undefined and is never pushed, so key names do not leak.
  defp fetch(a, {key, app_user} = pair) do
    case authorize(a, pair, Computed.definition(a.env_id, key)) do
      :ok -> Computed.get(a.env_id, key, app_user && usr(a, app_user))
      {:error, %Error{code: :forbidden}} when a.kind == :pk -> :hidden
      error -> error
    end
  end

  # 02 §11.3: a pk may subscribe only to its own token's sub for user-scoped keys; then the read matrix applies
  defp authorize(a, {_key, app_user}, d) do
    scope = if app_user, do: :user, else: :global

    cond do
      a.kind == :pk and app_user != nil and Auth.verify(a.env_id, a.user_token) != {:ok, app_user} ->
        {:error,
         Error.new(:identity_unverified, "a valid ket-user-token for this user is required")}

      match?(%{scope: ^scope}, d) ->
        Auth.check(a.kind, a.env_id, d, a.user_token, app_user)

      # undefined, or the other scope: reads as null
      true ->
        :ok
    end
  end

  defp valid?({key, user}),
    do:
      is_binary(key) and Regex.match?(Computed.key_format(), key) and
        (is_nil(user) or (is_binary(user) and byte_size(user) in 1..512))

  defp valid?(_), do: false

  defp id(_a, {key, nil}), do: {key, nil}
  defp id(a, {key, app_user}), do: {key, usr(a, app_user)}

  defp usr(a, app_user), do: Ket.ID.derive_user(a.env_id, :app_user, app_user)

  @doc false
  def payload({key, user}, e, version \\ nil),
    do: %{
      key: key,
      user: user,
      value: e && e.value,
      version: (e && e.version) || version,
      updated_at: e && e.updated_at,
      expires_at: e && e.expires_at
    }

  defp error_json(a, %Error{} = e, {key, user}) do
    code =
      if e.code == :identity_unverified and a.user_token != nil, do: :token_expired, else: e.code

    %{code: code, message: e.message, key: key, user: user}
  end

  defp invalid(msg), do: Error.new(:invalid_input, msg)
  defp now, do: System.monotonic_time(:millisecond)

  # --- SSE -----------------------------------------------------------------------------------------------------

  @doc "Serves `GET /c/v1/stream` for an authenticated `auth` (see the moduledoc)."
  def sse(conn, auth, pairs, ip) do
    started = System.monotonic_time()

    with :ok <- admit(auth, ip, :sse),
         {:ok, s, payloads} <- subscribe_or_release(auth, pairs, started) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> put_resp_header("cache-control", "no-cache")
        |> send_chunked(200)

      heartbeat()

      conn =
        case chunk(conn, ["retry: 2000\n\n" | Enum.map(payloads, &event/1)]) do
          {:ok, conn} -> loop(conn, s)
          {:error, _} -> conn
        end

      cleanup(auth, started)
      conn
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp subscribe_or_release(auth, pairs, started) do
    with {:error, _} = error <- subscribe(new(auth), pairs) do
      release(auth, :sse, started)
      error
    end
  end

  defp loop(conn, s) do
    receive do
      {:computed_changed, %{env_id: env} = msg} when env == s.auth.env_id ->
        loop(conn, changed(s, msg))

      :ket_cmp_flush ->
        {s, out} = flush(s)
        write(conn, s, out)

      :ket_cmp_heartbeat ->
        heartbeat()

        case recheck(s) do
          {:close, err} -> write(conn, s, [{:error, err}])
          {s, out} -> write(conn, s, [:ping | out])
        end

      # Bandit's own messages (HTTP/2 window updates, `:plug_conn` notices) stay for Bandit's selective receives
      other
      when not (is_tuple(other) and tuple_size(other) == 2 and
                    elem(other, 0) in [:bandit, :plug_conn]) ->
        loop(conn, s)
    end
  end

  # any error ends the stream: an SSE client cannot re-authenticate, so it reconnects with a fresh token
  defp write(conn, s, []), do: loop(conn, s)

  defp write(conn, s, out) do
    stop? = Enum.any?(out, &match?({:error, _}, &1))

    case chunk(conn, Enum.map(out, &event/1)) do
      {:ok, conn} when not stop? -> loop(conn, s)
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp event(:ping), do: ": ping\n\n"
  defp event({:error, err}), do: ["event: error\ndata: ", Jason.encode!(err), "\n\n"]
  defp event({:value, p}), do: event(p)
  defp event(%{version: nil} = p), do: ["event: value\ndata: ", Jason.encode!(p), "\n\n"]

  defp event(p),
    do: ["id: ", Integer.to_string(p.version), "\nevent: value\ndata: ", Jason.encode!(p), "\n\n"]

  @doc false
  def heartbeat, do: timer(:ket_cmp_heartbeat, config(:heartbeat_ms))

  # the refs stay in the process dictionary so an SSE stream can cancel them before its process serves another request
  defp timer(msg, ms) do
    ref = Process.send_after(self(), msg, ms)
    Process.put(msg, ref)
    ref
  end

  defp cleanup(auth, started) do
    release(auth, :sse, started)
    drain()
  end

  # keep-alive: the next request on this process must not see this stream's timers or changes
  defp drain do
    for msg <- [:ket_cmp_flush, :ket_cmp_heartbeat],
        ref = Process.delete(msg),
        do: Process.cancel_timer(ref)

    flush_mailbox()
  end

  defp flush_mailbox do
    receive do
      {:computed_changed, _} -> flush_mailbox()
      :ket_cmp_flush -> flush_mailbox()
      :ket_cmp_heartbeat -> flush_mailbox()
    after
      0 -> :ok
    end
  end
end
