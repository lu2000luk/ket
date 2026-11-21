defmodule Ket.Flags.Overrides do
  @moduledoc """
  Per-user flag overrides (05 §4.4 step 5, §10.4, OD-53): the User Store key `$flags.<flag key>` of a user, as the
  evaluator reads it: `%{"variant" => key, "expiresAt" => epoch_ms | nil, "source" => "member:mem_…" |
  "api:key_…" | "script:scv_…" | "<kind>:<id>", "setAt" => epoch_ms}`. A TTL also expires the User Store entry
  itself. An override is honoured only while the flag has `allow_user_overrides` in that env (which makes it
  server locality); it may be set either way, and `list/2` says when it is ignored.

  The user is `%{app_user_id: "…"}` (the app's user id; Ket derives its `usr_` the way the evaluator does) or
  `%{user_id: "usr_…"}`. Writes go through the user's shard owner, outside the caller's transaction (like
  `users.kv_set`): callers inside one call `sync/2` after their commit.
  """

  alias Ket.{Actor, Error, ID, UserKV}
  alias Ket.Flags.Store

  @prefix "$flags."
  @max_ttl_ms 365 * 86_400_000

  @type user :: %{optional(:app_user_id) => String.t(), optional(:user_id) => String.t()}

  @doc "The `usr_` id of `user` in `env_id`."
  @spec user_id(String.t(), user()) :: {:ok, String.t()} | {:error, Error.t()}
  def user_id(env_id, user) do
    case user do
      %{user_id: "usr_" <> _ = id} ->
        {:ok, id}

      %{app_user_id: app} when is_binary(app) and app != "" and byte_size(app) <= 256 ->
        {:ok, ID.derive_user(env_id, :app_user, app)}

      _ ->
        {:error, Error.new(:invalid_input, "pass app_user_id or user_id (usr_...)")}
    end
  end

  @doc """
  Sets `user`'s override of flag `key` to `variant` (opts: `ttl_ms`). Returns `{:ok, old, new}` (the override
  values, `old` nil when there was none).
  """
  @spec set(String.t(), String.t(), user(), String.t(), keyword(), Actor.t()) ::
          {:ok, map() | nil, map()} | {:error, Error.t()}
  def set(env_id, key, user, variant, opts, actor) do
    ttl = opts[:ttl_ms]
    now = System.os_time(:millisecond)

    with {:ok, flag} <- Store.get(env_id, key),
         :ok <- live(flag),
         :ok <-
           check(
             variant in Enum.map(flag.variants, & &1["key"]),
             "variant: must be a variant key of #{key}"
           ),
         :ok <-
           check(
             ttl == nil or (is_integer(ttl) and ttl in 1..@max_ttl_ms),
             "ttl_ms: 1 ms to 365 days"
           ),
         {:ok, usr} <- user_id(env_id, user),
         {:ok, old} <- current(env_id, usr, key) do
      value = %{
        "variant" => variant,
        "expiresAt" => ttl && now + ttl,
        "source" => source(actor),
        "setAt" => now
      }

      with {:ok, _} <- UserKV.put_reserved(env_id, usr, @prefix <> key, value, ttl_ms: ttl),
           do: {:ok, old, value}
    end
  end

  @doc "Removes `user`'s override of `key`. Returns `{:ok, old}` (nil when there was none)."
  @spec clear(String.t(), String.t(), user()) :: {:ok, map() | nil} | {:error, Error.t()}
  def clear(env_id, key, user) do
    with {:ok, usr} <- user_id(env_id, user),
         {:ok, old} <- current(env_id, usr, key),
         {:ok, _} <-
           UserKV.delete(%Actor{kind: :system, id: "system"}, env_id, usr, @prefix <> key),
         do: {:ok, old}
  end

  @doc """
  Every override of `user` in `env_id`, sorted by flag key: `%{flag_key, variant, source, set_at, expires_at
  (epoch ms or nil), ignored}`; `ignored` is true when the flag is missing, archived, lacks the variant or does not
  allow user overrides in this env.
  """
  @spec list(String.t(), user()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(env_id, user) do
    with {:ok, usr} <- user_id(env_id, user),
         {:ok, entries} <- UserKV.list(env_id, usr, @prefix) do
      flags = Map.new(Store.list(env_id), &{&1.key, &1})

      {:ok,
       for %{key: @prefix <> k, value: %{} = v} <- entries do
         f = flags[k]

         %{
           flag_key: k,
           variant: v["variant"],
           source: v["source"],
           set_at: v["setAt"],
           expires_at: v["expiresAt"],
           ignored:
             f == nil or not f.allow_user_overrides or
               v["variant"] not in Enum.map(f.variants, & &1["key"])
         }
       end}
    end
  end

  @doc "Waits until the user's override writes are on disk (call after the caller's transaction commits)."
  @spec sync(String.t(), user()) :: :ok
  def sync(env_id, user) do
    with {:ok, usr} <- user_id(env_id, user), do: UserKV.sync(env_id, usr)
    :ok
  end

  defp current(env_id, usr, key) do
    case UserKV.get(env_id, usr, @prefix <> key) do
      {:ok, %{value: %{} = v}} -> {:ok, v}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  defp live(%{archived_at: nil}), do: :ok
  defp live(f), do: {:error, Error.new(:conflict, "flag #{f.key} is archived")}

  defp source(%Actor{kind: :api_key, key_id: k}) when is_binary(k), do: "api:" <> k
  defp source(%Actor{kind: kind, id: id}) when is_binary(id), do: "#{kind}:#{id}"
  defp source(%Actor{kind: kind}), do: Atom.to_string(kind)

  defp check(true, _msg), do: :ok
  defp check(false, msg), do: {:error, Error.new(:invalid_input, msg)}
end
