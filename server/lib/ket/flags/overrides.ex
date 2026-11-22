defmodule Ket.Flags.Overrides do
  @moduledoc """
  Per-user flag overrides (05 §4.4 step 5, §10.4, OD-53): the User Store key `$flags.<flag key>` of a user, as the
  evaluator reads it: `%{"variant" => key, "expiresAt" => epoch_ms | nil, "source" => "member:mem_…" |
  "api:key_…" | "script:scv_…" | "<kind>:<id>", "setAt" => epoch_ms}`. A TTL also expires the User Store entry
  itself. An override is honoured only while the flag has `allow_user_overrides` in that env (which makes it
  server locality); it may be set either way, and `list/2` says when it is ignored.

  The user is `%{app_user_id: "…"}` (the app's user id; Ket derives its `usr_` the way the evaluator does) or
  `%{user_id: "usr_…"}`. Writes go through the user's shard owner, outside the caller's transaction (like
  `users.kv_set`): callers inside one call `sync/2` after their commit. Every writer (the Ops, `/f/v1/overrides`,
  the scripts' bridge op `flags.override`) goes through the `flags.*_override*` Ops, so each change is validated
  the same way and audited; `history/3` reads those audit rows back.
  """

  alias Ket.{Actor, Error, ID, UserKV}
  alias Ket.Flags.Store

  @prefix "$flags."
  @max_ttl_ms 365 * 86_400_000
  @system %Actor{kind: :system, id: "system"}
  @audited_ops ~w(flags.set_user_override flags.clear_user_override flags.clear_flag_overrides)
  @history_scan 1000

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
  Sets `user`'s override of flag `key` to `variant` (opts: `ttl_ms`, `timeout` of the shard write). Returns `{:ok, old, new}` (the override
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

      with {:ok, _} <-
             UserKV.put_reserved(
               env_id,
               usr,
               @prefix <> key,
               value,
               write_opts(ttl_ms: ttl, timeout: opts[:timeout])
             ),
           do: {:ok, old, value}
    end
  end

  @doc """
  Removes `user`'s override of `key` (opts: `timeout` of the shard write). Returns `{:ok, old}` (nil when there
  was none, and nothing is written); `not_found` when there was none and no flag `key` exists (a typo), so the
  override of a deleted flag can still be cleared.
  """
  @spec clear(String.t(), String.t(), user(), keyword()) ::
          {:ok, map() | nil} | {:error, Error.t()}
  def clear(env_id, key, user, opts \\ []) do
    with {:ok, usr} <- user_id(env_id, user),
         {:ok, old} <- current(env_id, usr, key),
         do: clear_current(env_id, key, usr, old, opts)
  end

  defp clear_current(env_id, key, _usr, nil, _opts) do
    if match?({:error, %Error{code: :not_found}}, Store.get(env_id, key)),
      do: {:error, Error.new(:not_found, "flag #{inspect(key)} not found")},
      else: {:ok, nil}
  end

  defp clear_current(env_id, key, usr, old, opts) do
    with {:ok, _} <-
           UserKV.delete(
             @system,
             env_id,
             usr,
             @prefix <> key,
             write_opts(timeout: opts[:timeout])
           ),
         do: {:ok, old}
  end

  defp write_opts(opts), do: Keyword.reject(opts, &is_nil(elem(&1, 1)))

  @doc """
  Every live override of `user` in `env_id`, sorted by flag key: `%{id (the flag's), flag_key, flag_name, variant, variants (the
  flag's variant keys), source, set_at, expires_at (epoch ms or nil), allow_user_overrides, ignored,
  ignored_reason}`. `ignored_reason` (nil when the override is served): `flag_missing`, `archived`,
  `variant_missing`, `overrides_disabled` (the flag does not allow user overrides in this env) or `flag_disabled`
  (the flag is off, which wins over an override, 05 §4.4 step 3).
  """
  @spec list(String.t(), user()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(env_id, user) do
    with {:ok, usr} <- user_id(env_id, user),
         {:ok, entries} <- UserKV.list(env_id, usr, @prefix) do
      flags = Map.new(Store.list(env_id, archived: true), &{&1.key, &1})
      now = System.os_time(:millisecond)

      {:ok,
       for %{key: @prefix <> k, value: %{} = v} <- entries, live?(v, now) do
         f = flags[k]
         reason = ignored_reason(f, v["variant"])

         %{
           id: f && f.id,
           flag_key: k,
           flag_name: f && f.name,
           variant: v["variant"],
           variants: variant_keys(f),
           source: v["source"],
           set_at: v["setAt"],
           expires_at: v["expiresAt"],
           allow_user_overrides: f != nil and f.allow_user_overrides == true,
           ignored: reason != nil,
           ignored_reason: reason
         }
       end}
    end
  end

  @doc """
  The flags of `env_id` an override can be added for on the user page: live flags with `allow_user_overrides`, by
  key, as `%{flag_key, flag_name, variants, enabled}`.
  """
  @spec available(String.t()) :: [map()]
  def available(env_id) do
    for f <- Store.list(env_id), f.allow_user_overrides do
      %{flag_key: f.key, flag_name: f.name, variants: variant_keys(f), enabled: f.enabled == true}
    end
  end

  @doc """
  The users holding an override of flag `key` in `env_id`, by `usr_` id (opts `limit`, `after`): a page of
  `%{user_id, variant, source, set_at, expires_at}`. Read from the persisted User Store, so a write appears once
  its user's owner has flushed it (`sync/2`).
  """
  @spec holders(String.t(), String.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def holders(env_id, key, opts) do
    with {:ok, {rows, next}} <- UserKV.holders(env_id, @prefix <> key, opts) do
      now = System.os_time(:millisecond)

      {:ok,
       {for %{value: %{} = v} = r <- rows, live?(v, now) do
          %{
            user_id: r.user_id,
            variant: v["variant"],
            source: v["source"],
            set_at: v["setAt"],
            expires_at: v["expiresAt"]
          }
        end, next}}
    end
  end

  @doc """
  Clears the overrides of flag `key` of up to `limit` users (the first page of `holders/3`). Returns
  `{:ok, cleared_user_ids, more?}`; callers inside a transaction `sync/2` each user after the commit.
  """
  @spec clear_flag(String.t(), String.t(), pos_integer()) ::
          {:ok, [String.t()], boolean()} | {:error, Error.t()}
  def clear_flag(env_id, key, limit) do
    with {:ok, {rows, next}} <- UserKV.holders(env_id, @prefix <> key, limit: limit),
         {:ok, ids} <- clear_each(env_id, key, rows),
         do: {:ok, ids, next != nil}
  end

  defp clear_each(env_id, key, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn r, {:ok, acc} ->
      case UserKV.delete(@system, env_id, r.user_id, @prefix <> key) do
        {:ok, _} -> {:cont, {:ok, acc ++ [r.user_id]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  @doc """
  The override changes of `env_id` from the audit log, newest first (05 §10.4 "appears in the flag's history"):
  opts `key` (one flag), `user_id` (one user), `limit` (default 50, at most 200), `after` (an `aud_` id, the
  `next` of the previous page). Returns `{entries, next}`; an entry is `%{id, op, flag_key, user_id, variant
  ([old, new]), expires_at ([old, new]), cleared (the users of a bulk clear), actor_kind, actor_id, on_behalf_of,
  at}`. One call reads at most 1000 audit rows, so a sparse filter can return a short page with a `next`.
  """
  @spec history(String.t(), String.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def history(org_id, env_id, opts) do
    limit = (opts[:limit] || 50) |> min(200) |> max(1)

    with {:ok, before} <- cursor(opts[:after]),
         {:ok, resource} <- history_resource(env_id, opts[:key]) do
      rows =
        Ket.Audit.recent(
          org_id,
          [env_id: env_id, ops: @audited_ops, resource_id: resource, before: before],
          @history_scan
        )

      {page, next} = take_history(rows, opts[:user_id], limit)
      {:ok, {Enum.map(page, &history_entry/1), next}}
    end
  end

  @doc "Waits until the user's override writes are on disk (call after the caller's transaction commits)."
  @spec sync(String.t(), user()) :: :ok
  def sync(env_id, user) do
    with {:ok, usr} <- user_id(env_id, user), do: UserKV.sync(env_id, usr)
    :ok
  end

  defp live?(v, now), do: not is_integer(v["expiresAt"]) or v["expiresAt"] > now

  defp variant_keys(nil), do: []
  defp variant_keys(f), do: for(%{"key" => k} <- f.variants || [], do: k)

  @doc """
  Why evaluation does not serve an override of `variant` on `flag` (an `EnvFlag`, nil when missing), or nil when it
  does; the `ignored_reason` of `list/2`.
  """
  @spec ignored_reason(map() | nil, String.t()) :: String.t() | nil
  def ignored_reason(nil, _variant), do: "flag_missing"
  def ignored_reason(%{archived_at: at}, _variant) when at != nil, do: "archived"

  def ignored_reason(f, variant) do
    cond do
      variant not in variant_keys(f) -> "variant_missing"
      f.allow_user_overrides != true -> "overrides_disabled"
      f.enabled != true -> "flag_disabled"
      true -> nil
    end
  end

  @doc """
  A warning for a stored override that cannot take effect in `flag`'s env (nil when it does): `allow_user_overrides`
  is off there, and/or the flag is disabled (a disabled flag serves its off value before overrides, 05 §4.4 step 3).
  Names every condition, not only the first.
  """
  @spec warning(map() | nil, String.t(), String.t()) :: String.t() | nil
  def warning(nil, key, _variant), do: "flag #{key} does not exist in this environment"

  def warning(flag, key, variant) do
    reasons =
      Enum.filter(
        [
          flag.allow_user_overrides != true &&
            "allow_user_overrides is off for #{key} in this environment",
          flag.enabled != true &&
            "#{key} is disabled in this environment (a disabled flag ignores overrides)",
          # archived / unknown variant: refused by set/6, listed by list/2
          if(flag.allow_user_overrides == true and flag.enabled == true,
            do: ignored_reason(flag, variant)
          )
        ],
        & &1
      )

    if reasons != [],
      do: "override of #{key} is stored but evaluation ignores it: " <> Enum.join(reasons, "; ")
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(id) when is_binary(id) do
    case ID.decode(id, "aud") do
      {:ok, _} -> {:ok, id}
      :error -> {:error, Error.new(:invalid_input, "after is not a cursor from this list")}
    end
  end

  # a flag's override rows carry its id as resource_id; an unknown key has no history
  defp history_resource(_env_id, nil), do: {:ok, nil}

  defp history_resource(env_id, key) do
    case Store.get(env_id, key) do
      {:ok, f} -> {:ok, f.id}
      {:error, %Error{code: :not_found}} -> {:ok, ""}
      e -> e
    end
  end

  # the first `limit` rows about `user` (every row without one); `next` resumes after the last row returned, or
  # after the last row read when a full scan did not fill the page
  defp take_history(rows, user, limit) do
    {matched, last} =
      Enum.reduce_while(rows, {[], nil}, fn r, {acc, _} ->
        acc = if about?(r.changes || %{}, user), do: [r | acc], else: acc
        if length(acc) == limit, do: {:halt, {acc, r.id}}, else: {:cont, {acc, r.id}}
      end)

    next = if length(matched) == limit or length(rows) == @history_scan, do: last
    {Enum.reverse(matched), next}
  end

  defp about?(_changes, nil), do: true

  defp about?(changes, user),
    do: match?([_, ^user], changes["user_id"]) or user in List.wrap(changes["cleared"])

  defp new_value([_, v]), do: v
  defp new_value(_), do: nil

  defp history_entry(r) do
    c = r.changes || %{}

    %{
      id: r.id,
      op: r.op,
      flag_key: c["flag_key"],
      user_id: new_value(c["user_id"]),
      variant: c["variant"],
      expires_at: c["expires_at"],
      cleared: c["cleared"],
      actor_kind: r.actor_kind,
      actor_id: r.actor_id,
      on_behalf_of: r.on_behalf_of,
      at: r.inserted_at
    }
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
