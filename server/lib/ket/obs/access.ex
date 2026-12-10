defmodule Ket.Obs.Access do
  @moduledoc """
  Who may call the query APIs and for which environment (21 §5.3.1):

    * the key comes as `Authorization: Bearer <key>` or HTTP Basic with the key as the password; it must be a
      live `sk`, `sat` or `pat` with the `obs` surface (`Ket.Keys.authenticate/3`, with the client IP for its
      allowlist); `analytics:read` in the env is the Op's own check
    * the tenant (env) is an `sk` key's own env, else `X-Scope-OrgID: <env_id>`, the Basic user name or the path
      form `/obs/v1/e/<env_id>/…`; the ways that are given must agree, and an `sk` named for another env is `403`
    * limits per key and node from the env's `obs_api` settings: `rate_per_minute` (a token bucket in
      `Ket.Ingest.RateLimit`, `429` with `Retry-After`) and `concurrency` queries in flight
  """

  alias Ket.Error
  alias Ket.Ingest.RateLimit
  alias Ket.Keys.Key
  alias Ket.Obs.Settings

  @kinds [:sk, :sat, :pat]

  @typedoc "What the transport read from the request."
  @type request :: %{
          token: String.t() | nil,
          user: String.t() | nil,
          tenant: String.t() | nil,
          path_env: String.t() | nil,
          ip: String.t() | nil
        }

  @doc """
  `{:ok, actor, env}` (the environment row) or `{:error, %Ket.Error{}}`: `unauthenticated` (401), `forbidden`
  (403: a key kind the APIs do not take, a tenant that is not the key's env), `invalid_input` (400: no tenant for a
  `sat`/`pat`, tenants that disagree), `not_found` (an unknown env).
  """
  @spec authenticate(request()) :: {:ok, Ket.Actor.t(), map()} | {:error, Error.t()}
  def authenticate(req) do
    with {:ok, actor} <- key(req),
         {:ok, tenant} <- tenant(req),
         {:ok, env_id} <- env_id(actor, tenant) do
      case Ket.Tenancy.get_environment(env_id) do
        nil -> {:error, Error.new(:not_found, "environment not found")}
        env -> {:ok, actor, env}
      end
    end
  end

  defp key(%{token: token, ip: ip}) when is_binary(token) do
    case Ket.Keys.authenticate(token, "obs", ip) do
      {:ok, %{key_kind: kind} = actor} when kind in @kinds ->
        {:ok, actor}

      {:ok, _actor} ->
        {:error,
         Error.new(:forbidden, "the query APIs take secret, service account and personal keys")}

      :error ->
        {:error,
         Error.new(
           :unauthenticated,
           "invalid, expired or revoked key, or a key without the obs surface"
         )}
    end
  end

  defp key(_req),
    do:
      {:error,
       Error.new(:unauthenticated, "missing credentials: Authorization: Bearer <key> or Basic")}

  defp tenant(req) do
    given =
      [req[:path_env], req[:tenant], basic_env(req[:user])]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    case given do
      [] -> {:ok, nil}
      [env] -> {:ok, env}
      _ -> {:error, Error.new(:invalid_input, "the request names more than one environment")}
    end
  end

  # Grafana sends a Basic user with every key; only an env id names a tenant
  defp basic_env("env_" <> _ = user), do: user
  defp basic_env(_user), do: nil

  defp env_id(%{key_kind: :sk, env_ids: [env]}, tenant) when tenant in [nil, env], do: {:ok, env}

  defp env_id(%{key_kind: :sk}, _tenant),
    do: {:error, Error.new(:forbidden, "the key belongs to another environment")}

  defp env_id(_actor, nil),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "name the environment: X-Scope-OrgID: <env_id>, the Basic user name or /obs/v1/e/<env_id>/"
       )}

  defp env_id(_actor, tenant), do: {:ok, tenant}

  @doc "`:ok` when `api` (tempo, jaeger or prometheus) is on for the env's `settings`, else `forbidden`."
  @spec enabled(map(), String.t()) :: :ok | {:error, Error.t()}
  def enabled(settings, api) do
    if settings[api] == false,
      do: {:error, Error.new(:forbidden, "the #{api} API is turned off for this environment")},
      else: :ok
  end

  @doc "`:ok` when `[from, to)` is a forward range within the env's `max_range_days` (or the `limit` named)."
  @spec range(map(), DateTime.t(), DateTime.t(), String.t()) :: :ok | {:error, Error.t()}
  def range(settings, from, to, limit \\ "max_range_days") do
    cond do
      DateTime.compare(from, to) != :lt ->
        {:error, Error.new(:invalid_input, "start must be before end")}

      DateTime.diff(to, from, :second) > settings[limit] * 86_400 ->
        {:error, Error.new(:invalid_input, "the range is longer than #{settings[limit]} days")}

      true ->
        :ok
    end
  end

  @doc """
  Runs `fun` under the key's limits (`settings`: `rate_per_minute`, `concurrency`): its result, or `rate_limited`
  (`details.retry_after`).
  """
  @spec limited(Ket.Actor.t(), map(), (-> result)) :: result | {:error, Error.t()}
        when result: term()
  def limited(actor, settings, fun) do
    with :ok <- charge(actor, settings, 1),
         do: in_flight(actor.key_id, settings["concurrency"] || 4, fun)
  end

  @doc "Takes `n` queries from the key's `rate_per_minute` bucket: `:ok` or `rate_limited` (`details.retry_after`)."
  @spec charge(Ket.Actor.t(), map(), pos_integer()) :: :ok | {:error, Error.t()}
  def charge(actor, settings, n) do
    rpm = settings["rate_per_minute"] || Settings.defaults()["rate_per_minute"]

    case RateLimit.check_api({:obs, actor.key_id}, n, {max(div(rpm, 60), 1), rpm}) do
      {:ok, _remaining, _reset} ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "too many queries", %{retry_after: secs})}
    end
  end

  @doc """
  Takes one of the key's live-tail slots (as many as its `concurrency`) for the calling process until it exits:
  `:ok` or `rate_limited`.
  """
  @spec tail_slot(Ket.Actor.t(), map()) :: :ok | {:error, Error.t()}
  def tail_slot(actor, settings) do
    table = RateLimit.table()

    cond do
      :ets.whereis(table) == :undefined ->
        :ok

      length(live(table, :obs_tail, actor.key_id)) >= (settings["concurrency"] || 4) ->
        {:error, Error.new(:rate_limited, "too many live tails for this key", %{retry_after: 1})}

      true ->
        :ets.insert(table, {{:obs_tail, actor.key_id, self()}, 0, 0})
        :ok
    end
  end

  @doc "Whether the actor's key is still live (not revoked or expired): read from the database."
  @spec live?(Ket.Actor.t()) :: boolean()
  def live?(%{key_id: id}) when is_binary(id) do
    case Ket.Keys.actor(%Key{id: id}) do
      {:ok, _actor, nil, _limits} -> true
      {:ok, _actor, expires_us, _limits} -> expires_us > System.os_time(:microsecond)
      :error -> false
    end
  end

  def live?(_actor), do: false

  # shortcut: check-then-insert, so racing requests can pass the per-node cap by a few; a per-key semaphore process
  # if that ever matters
  defp in_flight(key_id, max, fun) do
    table = RateLimit.table()

    # no limiter table on this node (an api node without the edge in tests): unlimited
    if :ets.whereis(table) == :undefined,
      do: fun.(),
      else: in_flight(table, key_id, max, fun)
  end

  defp in_flight(table, key_id, max, fun) do
    me = {:obs_inflight, key_id, self()}

    if length(live(table, :obs_inflight, key_id)) >= max do
      {:error,
       Error.new(:rate_limited, "too many queries in flight for this key", %{retry_after: 1})}
    else
      :ets.insert(table, {me, 0, System.monotonic_time(:millisecond)})

      try do
        fun.()
      after
        :ets.delete(table, me)
      end
    end
  end

  # the live processes holding a `tag` slot of the key; dead ones are dropped
  defp live(table, tag, key_id) do
    :ets.select(table, [{{{tag, key_id, :"$1"}, :_, :_}, [], [:"$1"]}])
    |> Enum.filter(fn pid ->
      Process.alive?(pid) or (:ets.delete(table, {tag, key_id, pid}) and false)
    end)
  end
end
