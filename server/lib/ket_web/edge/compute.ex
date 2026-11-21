defmodule KetWeb.Edge.Compute do
  @moduledoc """
  `GET /c/v1/compute/{key}?…params` and `POST /c/v1/compute:batch` (02 §11.2, 03 §6.2 `computed.compute:<key>`):
  read-through computed values.

  Auth is the `/c/v1` value matrix (`Ket.Computed.Auth`), checked before anything is read or run; an undefined key
  is `global` and `secret` (what `Ket.Computed.put/5` would define), so a pk reads it like a missing one (404).
  A user-scoped key computes for the user a valid `ket-user-token` proves (else `403 identity_unverified`); any
  verified user is in the ctx and in the cache key, so one user's value is never served to another.

  With handlers: a fresh cached result is served, else the hook runs once per `(env, key, user, params)` and its
  result is kept `ttlMs` (the handler's `ttl_ms`, else the definition's `ttl_seconds`, else 60 s). On failure a
  stale result is served (`"stale": true`), else `503 compute_failed`; no defined result is 404 and is remembered
  for #{div(5_000, 1000)} s (negative caching), so a key nobody computes does not invoke on every request. Without
  handlers the stored value (`Ket.Computed.get/3`) is served, 404 when missing.

  Cluster-wide singleflight: each `(env, key, user, params)` has one owner among the edge nodes (rendezvous hash,
  `Ket.Shard.owner/2` over `Ket.Cluster` group `:edge`); a non-owner asks the owner over `:erpc`, so concurrent
  misses on N nodes still run one invocation (the owner's `Ket.Computed.Results` courier). If the owner does not
  answer, this node computes itself.

  Write-through: a parameterless result (no query params) is also stored with `Ket.Computed.put/5` (actor
  `system`, `computed_by: "computed.compute"`, the result's ttl) when it is for the key's own scope (a global key
  computed without a user, a user-scoped key for its verified user), so `/c/v1/values`, the SSE and WebSocket
  streams and `computed.updated` webhooks see it. `refresh/3` is how the streams ask for that compute when a
  subscribed value is missing or has expired.

  Batch: `POST /c/v1/compute:batch` `{"items": [{"key", "params"?}]}` (1..#{20} items), each authorized and computed
  as above, concurrently; answers `{"items": [{"key", "params", "value", "expires_at", "stale"} | {"key",
  "params", "error": {"code", "message"}}]}` in order. It costs one rate token per item.

  Limits: at most #{32} params, a query string of at most #{4096} bytes, a value of at most #{64 * 1024} bytes JSON.
  Answers `{"key", "value", "expires_at", "stale"}` with `Cache-Control: private, max-age=min(time to expiry, 60)`.
  """
  import Plug.Conn

  alias Ket.{Computed, Error}
  alias Ket.Computed.{Auth, Definition, Results}
  alias Ket.Scripts.Dispatch
  alias KetWeb.Problem

  require Logger

  @max_params 32
  @max_query 4096
  @max_value 64 * 1024
  @default_ttl_ms 60_000
  @negative_ms 5_000
  @max_age 60
  @max_batch 20
  @profile_wait_ms 5

  @doc "Serves `GET /c/v1/compute/{key}` for the authenticated `/c/v1` caller `a`."
  def call(conn, key, a) do
    conn = fetch_query_params(conn)
    sub = verified(a)

    with {:ok, params} <- params(conn),
         {:ok, out} <- one(a, key, params, sub) do
      case out do
        {:value, value, until, stale?} -> respond(conn, key, value, until, stale?)
        :missing -> Problem.send(conn, not_found())
      end
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  @doc "The batch form (see the moduledoc): `items` is the decoded list."
  def batch(conn, items, a) do
    sub = verified(a)

    case batch_items(items) do
      {:ok, items} ->
        batch_reply(conn, items, a, sub)

      {:error, e} ->
        Problem.send(conn, e)
    end
  end

  defp batch_reply(conn, items, a, sub) do
    out =
      items
      |> Task.async_stream(fn {key, params} -> {key, params, one(a, key, params, sub)} end,
        max_concurrency: 8,
        timeout: 15_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(items)
      |> Enum.map(fn
        {{:ok, {key, params, {:ok, {:value, v, until, stale?}}}}, _} ->
          %{key: key, params: params, value: v, expires_at: at(until), stale: stale?}

        {{:ok, {key, params, {:ok, :missing}}}, _} ->
          item_error(key, params, not_found())

        {{:ok, {key, params, {:error, e}}}, _} ->
          item_error(key, params, e)

        {{:exit, _}, {key, params}} ->
          item_error(key, params, Error.new(:compute_failed, "the compute timed out"))
      end)

    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{items: out}))
  end

  defp item_error(key, params, %Error{code: code, message: msg}),
    do: %{key: key, params: params, error: %{code: code, message: msg}}

  defp batch_items(items) when is_list(items) and items != [] and length(items) <= @max_batch do
    if Enum.all?(items, &item?/1),
      do: {:ok, for(i <- items, do: {i["key"], i["params"] || %{}})},
      else: {:error, batch_error()}
  end

  defp batch_items(_), do: {:error, batch_error()}

  defp item?(%{"key" => k} = i) when is_binary(k) do
    p = i["params"] || %{}

    Map.keys(i) -- ["key", "params"] == [] and is_map(p) and map_size(p) <= @max_params and
      Enum.all?(p, fn {_, v} -> is_binary(v) and byte_size(v) <= @max_query end)
  end

  defp item?(_), do: false

  defp batch_error,
    do: Error.new(:invalid_input, ~s(items must be 1..#{@max_batch} of {"key", "params"?}))

  # {:ok, {:value, value, until, stale?} | :missing} | {:error, e}
  defp one(a, key, params, sub) do
    with {:ok, d} <- authorize(a, key, sub) do
      hook = "computed.compute:" <> key

      case Dispatch.handlers(a.env_id, hook) do
        [] -> stored(a, d, sub)
        hs -> compute(a.env_id, d, hook, params, sub, ttl(hs, d))
      end
    end
  end

  @doc """
  Runs the compute of `{key, app_user}` (no params) in the background when `key` has handlers, for a stream whose
  subscribed value is missing or expired: the result is written through (see the moduledoc), so the stream's own
  change subscription pushes it. A no-op without handlers or when a fresh result is already kept.
  """
  @spec refresh(String.t(), String.t(), String.t() | nil) :: :ok
  def refresh(env_id, key, app_user) do
    hook = "computed.compute:" <> key

    case Dispatch.handlers(env_id, hook) do
      [] ->
        :ok

      hs ->
        d =
          Computed.definition(env_id, key) ||
            %Definition{key: key, scope: :global, visibility: :secret}

        background_compute(env_id, d, hook, app_user, ttl(hs, d))
    end
  end

  # only for the key's own scope: a global key without a user, a user key with one
  defp background_compute(env_id, %Definition{scope: scope} = d, hook, app_user, ttl)
       when (scope == :user and app_user != nil) or (scope == :global and app_user == nil) do
    {:ok, _} = Task.start(fn -> compute(env_id, d, hook, %{}, app_user, ttl) end)
    :ok
  end

  defp background_compute(_env_id, _d, _hook, _app_user, _ttl), do: :ok

  @doc false
  # the ctx `user` of a verified end user (03 §7 HookUser): id, appId, verified, the profile cached at the user's
  # shard owner (props, counts, lastSeenAt; `propsLoaded: false` when it is not there within 5 ms) and the
  # per-user flag overrides (`flags`: flag key -> variant, from the reserved `$flags.` KV namespace)
  def user_ctx(_env_id, nil), do: nil

  def user_ctx(env_id, sub) do
    id = Ket.ID.derive_user(env_id, :app_user, sub)

    Map.merge(
      %{
        id: id,
        appId: sub,
        anonymousId: nil,
        verified: true,
        props: %{},
        propsLoaded: false,
        counts: %{},
        devices: [],
        flags: overrides(env_id, id)
      },
      profile(env_id, id)
    )
  end

  defp profile(env_id, id) do
    case Ket.Shard.user_profile(env_id, id, timeout: @profile_wait_ms) do
      {:ok, p} ->
        %{
          props: Map.get(p, :props) || %{},
          propsLoaded: true,
          counts: Map.get(p, :event_counts) || %{},
          lastSeenAt: Map.get(p, :last_seen)
        }

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  defp overrides(env_id, id) do
    case Ket.UserKV.list(env_id, id, "$flags.") do
      {:ok, entries} ->
        now = System.os_time(:millisecond)

        for %{key: "$flags." <> flag, value: %{"variant" => v} = o} <- entries,
            is_binary(v),
            o["expiresAt"] == nil or o["expiresAt"] > now,
            into: %{},
            do: {flag, v}

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  @doc false
  def verified(a) do
    case Auth.verify(a.env_id, a.user_token) do
      {:ok, sub} -> sub
      :error -> nil
    end
  end

  defp params(conn) do
    p = conn.query_params

    if byte_size(conn.query_string) <= @max_query and map_size(p) <= @max_params and
         Enum.all?(p, fn {_, v} -> is_binary(v) end),
       do: {:ok, p},
       else: {:error, invalid("params must be at most #{@max_params} flat strings")}
  end

  defp authorize(a, key, sub) do
    d =
      Computed.definition(a.env_id, key) ||
        %Definition{key: key, scope: :global, visibility: :secret}

    case Auth.check(a.kind, a.env_id, d, a.user_token, sub) do
      :ok when d.scope == :user and sub == nil ->
        {:error,
         Error.new(:identity_unverified, "a user-scoped key needs a valid ket-user-token")}

      :ok ->
        {:ok, d}

      # a pk reads a secret key like an undefined one
      {:error, %Error{code: :forbidden}} ->
        {:error, not_found()}

      error ->
        error
    end
  end

  defp stored(a, d, sub) do
    user = if d.scope == :user, do: Ket.ID.derive_user(a.env_id, :app_user, sub)

    case Computed.get(a.env_id, d.key, user) do
      {:ok, nil} ->
        {:ok, :missing}

      {:ok, e} ->
        {:ok,
         {:value, e.value, e.expires_at && DateTime.to_unix(e.expires_at, :millisecond), false}}

      {:error, err} ->
        {:error, err}
    end
  end

  defp compute(env_id, d, hook, params, sub, ttl) do
    cache_key = {env_id, d.key, sub, params}

    out =
      case owner(cache_key) do
        nil -> fetch_local(env_id, d, hook, params, sub, ttl)
        node -> fetch_remote(node, [env_id, d, hook, params, sub, ttl])
      end

    case out do
      {:ok, value, until, stale?} -> {:ok, {:value, value, until, stale?}}
      {:none, _} -> {:ok, :missing}
      {:error, _} = e -> e
    end
  end

  # nil: this node owns the key (or it is alone)
  defp owner(cache_key) do
    case Ket.Shard.owner(cache_key, Ket.Cluster.members(:edge)) do
      n when n in [nil, node()] -> nil
      n -> n
    end
  end

  defp fetch_remote(node, args) do
    :erpc.call(node, __MODULE__, :fetch_owned, args, 15_000)
  catch
    _, _ -> apply(__MODULE__, :fetch_owned, args)
  end

  @doc false
  # runs on the key's owner node
  def fetch_owned(env_id, d, hook, params, sub, ttl),
    do: fetch_local(env_id, d, hook, params, sub, ttl)

  defp fetch_local(env_id, d, hook, params, sub, ttl),
    do:
      Results.fetch({env_id, d.key, sub, params}, fn -> run(env_id, d, hook, params, sub, ttl) end)

  defp run(env_id, d, hook, params, sub, ttl) do
    ctx = fn -> %{key: d.key, params: params, user: user_ctx(env_id, sub)} end

    # globally unique, see KetWeb.Edge.ScriptRoute (a repeated idem key turns user.kv writes into replays)
    trigger = "cmp:" <> Ecto.UUID.generate()

    case Dispatch.run(env_id, hook, ctx, trigger_id: trigger, user: sub) do
      {:ok, %{results: [value | _]}} ->
        if byte_size(Jason.encode!(value)) <= @max_value do
          write_through(env_id, d, params, sub, value, ttl)
          {:ok, value, ttl}
        else
          {:error, failed(:invalid_result)}
        end

      {:ok, %{results: []}} ->
        {:none, min(@negative_ms, ttl)}

      # the handlers went away since the lookup
      :none ->
        {:none, min(@negative_ms, ttl)}

      {:error, %Error{details: details}} ->
        {:error, failed(details[:status])}
    end
  end

  @actor %Ket.Actor{kind: :system, id: "computed.compute"}

  # only a result that is the key's own value: no params, and the scope's subject
  defp write_through(env_id, d, params, sub, value, ttl) when params == %{} do
    user =
      cond do
        d.scope == :global and sub == nil -> {:ok, nil}
        d.scope == :user and sub != nil -> {:ok, Ket.ID.derive_user(env_id, :app_user, sub)}
        true -> :skip
      end

    with {:ok, user} <- user,
         {:error, e} <- Computed.put(@actor, env_id, d.key, value, user_id: user, ttl_ms: ttl) do
      Logger.warning("computed.compute write-through of #{d.key} failed: #{e.code}")
    end

    :ok
  end

  defp write_through(_env_id, _d, _params, _sub, _value, _ttl), do: :ok

  # 03 §7: `computed.value(k, {ttlMs})`, default 60 s
  defp ttl(handlers, d) do
    Enum.find_value(handlers, & &1[:ttl_ms]) || (d.ttl_seconds && d.ttl_seconds * 1000) ||
      @default_ttl_ms
  end

  defp at(nil), do: nil
  defp at(until), do: DateTime.from_unix!(until, :millisecond)

  defp respond(conn, key, value, until, stale?) do
    max_age =
      cond do
        stale? -> 0
        until == nil -> @max_age
        true -> (until - System.system_time(:millisecond)) |> div(1000) |> max(0) |> min(@max_age)
      end

    conn
    |> put_resp_header("cache-control", "private, max-age=#{max_age}")
    |> put_resp_content_type("application/json")
    |> send_resp(
      200,
      Jason.encode!(%{key: key, value: value, expires_at: at(until), stale: stale?})
    )
  end

  defp failed(status),
    do: Error.new(:compute_failed, "the compute hook failed", %{status: status})

  defp not_found, do: Error.new(:not_found, "no such value")
  defp invalid(msg), do: Error.new(:invalid_input, msg)
end
