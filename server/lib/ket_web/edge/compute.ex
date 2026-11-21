defmodule KetWeb.Edge.Compute do
  @moduledoc """
  `GET /c/v1/compute/{key}?…params` (02 §11.2, 03 §6.2 `computed.compute:<key>`): a read-through computed value.

  Auth is the `/c/v1` value matrix (`Ket.Computed.Auth`), checked before anything is read or run; an undefined key
  is `global` and `secret` (what `Ket.Computed.put/5` would define), so a pk reads it like a missing one (404).
  A user-scoped key computes for the user a valid `ket-user-token` proves (else `403 identity_unverified`); any
  verified user is in the ctx and in the cache key, so one user's value is never served to another.

  With handlers: a fresh cached result is served, else the hook runs once per `(env, key, user, params)`
  (`Ket.Computed.Results`) and its result is kept `ttlMs` (the handler's `ttl_ms`, else the definition's
  `ttl_seconds`, else 60 s). On failure a stale result is served (`"stale": true`), else `503 compute_failed`;
  no defined result is 404. Without handlers the stored value (`Ket.Computed.get/3`) is served, 404 when missing.

  Limits: at most #{32} params, a query string of at most #{4096} bytes, a value of at most #{64 * 1024} bytes JSON.
  Answers `{"key", "value", "expires_at", "stale"}` with `Cache-Control: private, max-age=min(time to expiry, 60)`.
  """
  import Plug.Conn

  alias Ket.{Computed, Error}
  alias Ket.Computed.{Auth, Definition, Results}
  alias Ket.Scripts.Dispatch
  alias KetWeb.Problem

  @max_params 32
  @max_query 4096
  @max_value 64 * 1024
  @default_ttl_ms 60_000
  @max_age 60

  @doc "Serves `GET /c/v1/compute/{key}` for the authenticated `/c/v1` caller `a`."
  def call(conn, key, a) do
    conn = fetch_query_params(conn)
    sub = verified(a)

    with {:ok, params} <- params(conn),
         {:ok, d} <- authorize(a, key, sub) do
      hook = "computed.compute:" <> key

      case Dispatch.handlers(a.env_id, hook) do
        [] -> stored(conn, a, d, sub)
        hs -> compute(conn, a, key, hook, params, sub, ttl(hs, d))
      end
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  @doc false
  # the ctx `user` of a verified end user (03 §7 HookUser: id, appId, verified)
  def user_ctx(_env_id, nil), do: nil

  def user_ctx(env_id, sub),
    do: %{id: Ket.ID.derive_user(env_id, :app_user, sub), appId: sub, verified: true}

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

  defp stored(conn, a, d, sub) do
    user = if d.scope == :user, do: Ket.ID.derive_user(a.env_id, :app_user, sub)

    case Computed.get(a.env_id, d.key, user) do
      {:ok, nil} ->
        Problem.send(conn, not_found())

      {:ok, e} ->
        until = e.expires_at && DateTime.to_unix(e.expires_at, :millisecond)
        respond(conn, d.key, e.value, until, false)

      {:error, err} ->
        Problem.send(conn, err)
    end
  end

  defp compute(conn, a, key, hook, params, sub, ttl) do
    run = fn -> run(a, key, hook, params, sub, ttl) end

    case Results.fetch({a.env_id, key, sub, params}, run) do
      {:ok, value, until, stale?} -> respond(conn, key, value, until, stale?)
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp run(a, key, hook, params, sub, ttl) do
    ctx = fn -> %{key: key, params: params, user: user_ctx(a.env_id, sub)} end
    trigger = "cmp:" <> Integer.to_string(System.unique_integer([:positive]))

    case Dispatch.run(a.env_id, hook, ctx, trigger_id: trigger, user: sub) do
      {:ok, %{results: [value | _]}} ->
        if byte_size(Jason.encode!(value)) <= @max_value,
          do: {:ok, value, ttl},
          else: {:error, failed(:invalid_result)}

      {:ok, %{results: []}} ->
        {:error, not_found()}

      # the handlers went away since the lookup
      :none ->
        {:error, not_found()}

      {:error, %Error{details: details}} ->
        {:error, failed(details[:status])}
    end
  end

  # 03 §7: `computed.value(k, {ttlMs})`, default 60 s
  defp ttl(handlers, d) do
    Enum.find_value(handlers, & &1[:ttl_ms]) || (d.ttl_seconds && d.ttl_seconds * 1000) ||
      @default_ttl_ms
  end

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
      Jason.encode!(%{
        key: key,
        value: value,
        expires_at: until && DateTime.from_unix!(until, :millisecond),
        stale: stale?
      })
    )
  end

  defp failed(status),
    do: Error.new(:compute_failed, "the compute hook failed", %{status: status})

  defp not_found, do: Error.new(:not_found, "no such value")
  defp invalid(msg), do: Error.new(:invalid_input, msg)
end
