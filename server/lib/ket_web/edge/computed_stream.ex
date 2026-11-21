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
    the latest versions only. A delete (or expiry) is a `value` event with `"value": null` and the new version.
  - Access follows `Ket.Computed.Auth` at subscribe (a forbidden key fails the whole request, like a list read) and
    again on every push and heartbeat. A pk subscribing to user-scoped keys needs a `ket-user-token` whose `sub` is
    that user, whatever the visibility. When a check fails later (token expired, visibility changed, key revoked) the
    stream sends `event: error` (`{"code","message","key","user"}`, `code` `token_expired` when the token stopped
    verifying) and ends.
  - Pushes per connection are coalesced to at most one per #{250} ms; the queue is the set of changed keys (at most
    #{100} per connection, latest version wins), so a slow client never grows memory.
  - Limits: #{100} `(key, user)` pairs per connection, #{20} connections per IP per pk key (`429 rate_limited`),
    #{50_000} per env (`503 unavailable`). Heartbeat (SSE comment, WebSocket ping) every 25 s.

  Config `config :ket, #{inspect(__MODULE__)}`: `heartbeat_ms`, `coalesce_ms`, `idle_ms`, `auth_timeout_ms`,
  `max_per_ip`, `env_max`. Telemetry: `[:ket, :computed, :stream, :start | :stop | :push | :rejected]`, metadata
  `transport` (`:sse` | `:ws`), `env_id`, `pid` (`:stop` adds `duration` in native units, `:push` `count`,
  `:rejected` `reason`).

  Shortcut: every connection subscribes to `Ket.Computed.topic/1` itself instead of the per-node
  `Ket.Computed.Subscriptions` `:pg` fan-out of 02 §11.3, and the caps are counted per node; add both when the
  F4b/C3 budgets need them.
  """
  import Plug.Conn

  alias Ket.{Computed, Error, Keys}
  alias Ket.Computed.Auth
  alias KetWeb.Problem

  @max_pairs 100
  @registry __MODULE__
  @defaults [
    heartbeat_ms: 25_000,
    coalesce_ms: 250,
    idle_ms: 90_000,
    auth_timeout_ms: 10_000,
    max_per_ip: 20,
    env_max: 50_000
  ]

  # subs: %{{key, usr_ | nil} => {{key, app_user_id | nil}, last sent version}}; dirty: %{same id => version}
  defstruct [:auth, subs: %{}, dirty: %{}, timer: nil, flushed_at: nil]

  @type pair :: {String.t(), String.t() | nil}

  @doc "The registry of live connections (caps); started per node by `Ket.Application`."
  def child_spec(_),
    do: Registry.child_spec(keys: :duplicate, name: @registry)

  @doc false
  def config(name),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), name, @defaults[name])

  # --- connection admission ------------------------------------------------------------------------------------

  @doc "Admits a connection of `auth` from `ip` under the caps and subscribes the calling process to the env's changes."
  @spec admit(map(), String.t(), :sse | :ws) :: :ok | {:error, Error.t()}
  def admit(auth, ip, transport) do
    # shortcut: count then register is not atomic, so a burst may pass a cap by a few connections
    cond do
      Registry.count_match(@registry, {:env, auth.env_id}, :_) >= config(:env_max) ->
        reject(
          auth,
          transport,
          Error.new(:unavailable, "too many computed streams in this environment", %{
            retry_after: 60
          })
        )

      auth.kind == :pk and
          Registry.count_match(@registry, {:ip, auth.key_id, ip}, :_) >= config(:max_per_ip) ->
        reject(
          auth,
          transport,
          Error.new(:rate_limited, "too many computed streams from this address for this key")
        )

      true ->
        {:ok, _} = Registry.register(@registry, {:env, auth.env_id}, nil)
        {:ok, _} = Registry.register(@registry, {:ip, auth.key_id, ip}, nil)
        Phoenix.PubSub.subscribe(Ket.PubSub, Computed.topic(auth.env_id))
        :telemetry.execute([:ket, :computed, :stream, :start], %{count: 1}, meta(auth, transport))
        :ok
    end
  end

  @doc "Undoes `admit/3` (the process may serve further requests on a keep-alive connection)."
  def release(auth, ip, transport, started) do
    Registry.unregister(@registry, {:env, auth.env_id})
    Registry.unregister(@registry, {:ip, auth.key_id, ip})
    Phoenix.PubSub.unsubscribe(Ket.PubSub, Computed.topic(auth.env_id))

    :telemetry.execute(
      [:ket, :computed, :stream, :stop],
      %{duration: System.monotonic_time() - started},
      meta(auth, transport)
    )
  end

  defp reject(auth, transport, e) do
    :telemetry.execute(
      [:ket, :computed, :stream, :rejected],
      %{count: 1},
      Map.put(meta(auth, transport), :reason, e.code)
    )

    {:error, e}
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
    pairs = Enum.uniq(pairs)
    ids = Map.new(pairs, &{id(s.auth, &1), &1})

    cond do
      pairs == [] or not Enum.all?(pairs, &valid?/1) ->
        {:error, invalid("keys must be 1..#{@max_pairs} computed keys and user an app user id")}

      map_size(Map.merge(s.subs, ids)) > @max_pairs ->
        {:error, invalid("at most #{@max_pairs} (key, user) subscriptions per connection")}

      true ->
        pairs |> Enum.map(&{&1, fetch(s.auth, &1)}) |> add(s)
    end
  end

  defp add(results, s) do
    case Enum.find(results, &match?({_, {:error, _}}, &1)) do
      {_, error} ->
        error

      nil ->
        subs =
          Enum.reduce(results, s.subs, fn {pair, {:ok, e}}, acc ->
            Map.put(acc, id(s.auth, pair), {pair, (e && e.version) || 0})
          end)

        {:ok, %{s | subs: subs, flushed_at: now()},
         for({pair, {:ok, e}} <- results, do: payload(pair, e))}
    end
  end

  @doc "Drops `pairs` from the subscriptions."
  def unsubscribe(%__MODULE__{} = s, pairs) do
    ids = Enum.map(pairs, &id(s.auth, &1))
    %{s | subs: Map.drop(s.subs, ids), dirty: Map.drop(s.dirty, ids)}
  end

  @doc "Replaces the key and user token of the connection (a WebSocket re-`auth`)."
  def reauth(%__MODULE__{} = s, auth), do: %{s | auth: auth}

  @doc "Whether no pair is subscribed."
  def empty?(%__MODULE__{subs: subs}), do: subs == %{}

  @doc "Notes a `{:computed_changed, msg}`; schedules a `:ket_cmp_flush` message to the calling process."
  def changed(%__MODULE__{} = s, %{key: key, user_id: user, version: v}) do
    case s.subs do
      %{{^key, ^user} => {_, last}} when v > last ->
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
  version, `{:error, error_json}` for a pair that is no longer readable (it is dropped).
  """
  def flush(%__MODULE__{} = s) do
    {s, out} =
      Enum.reduce(s.dirty, {s, []}, fn {id, v}, {s, out} ->
        case s.subs do
          %{^id => {pair, last}} -> push(s, id, pair, last, v, out)
          _ -> {s, out}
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

    {%{s | dirty: %{}, timer: nil, flushed_at: now()}, out}
  end

  defp push(s, id, pair, last, v, out) do
    case fetch(s.auth, pair) do
      {:ok, e} ->
        # a missing entry is a delete or an expiry: the message's version is the newest
        version = if e, do: e.version, else: v

        if version > last,
          do:
            {%{s | subs: Map.put(s.subs, id, {pair, version})},
             [{:value, payload(pair, e, version)} | out]},
          else: {s, out}

      {:error, e} ->
        {%{s | subs: Map.delete(s.subs, id)}, [{:error, error_json(s.auth, e, pair)} | out]}
    end
  end

  @doc """
  The heartbeat check: `{:close, error_json}` when the key no longer authenticates, else `{state, errors}` with the
  pairs whose access check now fails (an expired `ket-user-token`) dropped.
  """
  def recheck(%__MODULE__{auth: a} = s) do
    case Keys.authenticate_public(a.token) do
      {:ok, %{env_id: env}} when env == a.env_id ->
        Enum.reduce(s.subs, {s, []}, &recheck_pair(a, &1, &2))

      _ ->
        {:close, %{code: :unauthenticated, message: "the key is no longer valid"}}
    end
  end

  defp recheck_pair(a, {id, {{key, _} = pair, _}}, {s, errors}) do
    case authorize(a, pair, Computed.definition(a.env_id, key)) do
      :ok -> {s, errors}
      {:error, e} -> {%{s | subs: Map.delete(s.subs, id)}, [error_json(a, e, pair) | errors]}
    end
  end

  # --- access and reads ----------------------------------------------------------------------------------------

  defp fetch(a, {key, app_user} = pair) do
    with {:ok, d, entry} <- Computed.read(a.env_id, key, app_user && usr(a, app_user)),
         :ok <- authorize(a, pair, d),
         do: {:ok, entry}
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
         {:ok, s, payloads} <- subscribe_or_release(auth, ip, pairs, started) do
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

      cleanup(auth, ip, started)
      conn
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp subscribe_or_release(auth, ip, pairs, started) do
    with {:error, _} = error <- subscribe(new(auth), pairs) do
      release(auth, ip, :sse, started)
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
          {s, errors} -> write(conn, s, [:ping | Enum.map(errors, &{:error, &1})])
        end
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

  defp cleanup(auth, ip, started) do
    release(auth, ip, :sse, started)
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
