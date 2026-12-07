defmodule Ket.UserKV do
  @moduledoc """
  User Store (OD-18, 02 §9.5): per-user key/value, owned by Ket. Every write for a user goes through the user's
  `Ket.Shard` owner (key `{env_id, {:kv, user_id}}`), so writes are serialized and exactly-once under retries when
  they carry `idem:`. Persisted per key in `user_kv_entries` (`Ket.UserKV.Store`), change log in ClickHouse.

  Keys are 1..200 bytes. Values are JSON (nil, booleans, numbers, strings, lists, string-keyed maps), at most 16 KiB
  encoded; at most 1,000 keys and 1 MiB per user. Versions are positive integers, monotonic per user (a CAS token).

  Keys starting with `$` are reserved for Ket (`$flags.`, `$offer.`, `$exp.`, `$policy.`, `$iam.`,
  `$inbox`): only an actor of
  kind `:system` may write them; every other actor (scripts, API keys, members, agents) gets `invalid_input` with
  `details.reason == "reserved_key"`. Reads are not restricted. Internal features write them with `put_reserved/5`.

  Write options: `ttl_ms:` (set/cas/incr; `incr` keeps the expiry when omitted), `idem:` (a retry with the same id
  never applies twice; the owner remembers the last 64 per user, 02 §9.5), `durable: true`, `timeout:`.
  A successful write of a `$flags.`, `$offer.`, `$policy.`, `$iam.` or `$inbox` key broadcasts
  `{:uflag_changed, env_id, user_id}` on `flag_topic/2` (`uflag:<env_id>:<usr_id>`, 05 §8), which open client flag
  streams of that user follow (in-app eligibility, 05 §11.6); a TTL expiry broadcasts nothing (the evaluator checks
  `expiresAt` itself).

  Not done yet: the 24 h age limit of idem keys.
  """
  use Boundary,
    deps: [Ket.Analytics, Ket.Actor, Ket.Error, Ket.ID, Ket.Repo, Ket.Shard],
    exports: [Store, Sweeper]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Repo, Shard}
  alias Ket.Repo.Page
  alias Ket.Shard.Store.DB
  alias Ket.UserKV.{State, Store}

  @max_key 200
  @max_value 16_384
  @update_tries 5
  @write_opts [:idem, :durable, :timeout]
  # 05 §8: writes of these namespaces reach the user's open flag streams
  @notify ["$flags.", "$offer.", "$policy.", "$iam.", "$inbox"]

  @type entry :: %{
          key: String.t(),
          value: term(),
          version: pos_integer(),
          expires_at: DateTime.t() | nil
        }

  @doc "The shard key of a user's KV."
  def shard_key(env_id, user_id), do: {env_id, {:kv, user_id}}

  @spec get(String.t(), String.t(), String.t()) :: {:ok, entry() | nil} | {:error, Error.t()}
  def get(env_id, user_id, key) do
    with :ok <- check_user(user_id), do: read(env_id, user_id, {State, :get, [key, now()]})
  end

  @spec get_many(String.t(), String.t(), [String.t()]) ::
          {:ok, %{String.t() => entry()}} | {:error, Error.t()}
  def get_many(env_id, user_id, keys) do
    with :ok <- check_user(user_id), do: read(env_id, user_id, {State, :get_many, [keys, now()]})
  end

  @doc "The user's live entries whose key starts with `prefix` (default all), sorted by key."
  @spec list(String.t(), String.t(), String.t()) :: {:ok, [entry()]} | {:error, Error.t()}
  def list(env_id, user_id, prefix \\ "") do
    with :ok <- check_user(user_id), do: read(env_id, user_id, {State, :list, [prefix, now()]})
  end

  @doc """
  The users of `env_id` holding the live `$flags.` key `key`, by `usr_` id: a page (`Ket.Repo.Page`, opts `limit`,
  `after`) of `%{user_id, value, version, expires_at}`. Read from `user_kv_entries`, so a write the user's owner has
  not flushed yet shows up after its flush (`sync/2`).
  """
  @spec holders(String.t(), String.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def holders(env_id, "$flags." <> _ = key, opts \\ []) do
    now = DateTime.utc_now()

    # the literal LIKE term matches the partial index user_kv_entries_flag_overrides_index
    q =
      from r in Store.Row,
        where:
          r.env_id == ^env_id and r.key == ^key and fragment("? LIKE '$flags.%'", r.key) and
            (is_nil(r.expires_at) or r.expires_at > ^now)

    with {:ok, {rows, next}} <-
           Page.query(q, [asc: :user_id], opts[:limit], opts[:after]) do
      {:ok,
       {for(
          r <- rows,
          do: %{
            user_id: r.user_id,
            value: Jason.decode!(r.value),
            version: r.version,
            expires_at: r.expires_at
          }
        ), next}}
    end
  end

  @doc """
  Sets `key` to `value` if its version is `expect`: `nil` (the key must not exist) or an integer; `:any` skips the
  check. `value` may be `:delete`. Returns `{:ok, %{value, version}}` or a `conflict` error with `details.version`
  (nil when the key does not exist).
  """
  @spec cas(
          Actor.t(),
          String.t(),
          String.t(),
          String.t(),
          nil | :any | pos_integer(),
          term(),
          keyword()
        ) ::
          {:ok, %{value: term(), version: pos_integer() | nil}} | {:error, Error.t()}
  def cas(%Actor{} = actor, env_id, user_id, key, expect, value, opts \\ []) do
    op = if value == :delete, do: {:ok, :delete}, else: set_op(value)

    with :ok <- check_user(user_id),
         :ok <- check_key(actor, key),
         {:ok, op} <- op,
         {:ok, ttl} <- check_ttl(opts[:ttl_ms]) do
      write(env_id, user_id, [key, expect, op, ttl, actor.id, now()], opts)
    end
  end

  @doc "Unconditional `cas/7`."
  def set(actor, env_id, user_id, key, value, opts \\ []),
    do: cas(actor, env_id, user_id, key, :any, value, opts)

  def delete(actor, env_id, user_id, key, opts \\ []),
    do: cas(actor, env_id, user_id, key, :any, :delete, opts)

  @doc "Adds `by` to the number at `key` (a missing key counts as 0); returns `{:ok, %{value, version}}`."
  @spec incr(Actor.t(), String.t(), String.t(), String.t(), number(), keyword()) ::
          {:ok, %{value: number(), version: pos_integer()}} | {:error, Error.t()}
  def incr(%Actor{} = actor, env_id, user_id, key, by \\ 1, opts \\ []) do
    with :ok <- check_user(user_id),
         :ok <- check_key(actor, key),
         :ok <- if(is_number(by), do: :ok, else: invalid("by must be a number", "invalid_value")),
         {:ok, ttl} <- check_ttl(opts[:ttl_ms]) do
      write(env_id, user_id, [key, :any, {:incr, by}, ttl, actor.id, now()], opts)
    end
  end

  @doc """
  The script `set(key, fn old -> new end)`: a CAS loop (at most #{@update_tries} tries, then `conflict`). `fun` gets
  the current value (nil if none) and returns the new one. With `idem:` every try uses its own derived id, so a replay
  of the whole call returns what the first run stored and applies nothing again; a `fun` with side effects is not
  idempotent (03 §6.3).
  """
  @spec update(Actor.t(), String.t(), String.t(), String.t(), (term() -> term()), keyword()) ::
          {:ok, %{value: term(), version: pos_integer()}} | {:error, Error.t()}
  def update(%Actor{} = actor, env_id, user_id, key, fun, opts \\ []) when is_function(fun, 1),
    do: update_loop(actor, [env_id, user_id, key], fun, opts, 1)

  defp update_loop(actor, [env_id, user_id, key] = id, fun, opts, n) do
    with {:ok, current} <- get(env_id, user_id, key) do
      {old, version} = if current, do: {current.value, current.version}, else: {nil, nil}
      opts2 = Keyword.update(opts, :idem, nil, &(&1 && "#{&1}/#{n}"))
      result = cas(actor, env_id, user_id, key, version, fun.(old), opts2)

      if conflict?(result) and n < @update_tries,
        do: update_loop(actor, id, fun, opts, n + 1),
        else: result
    end
  end

  defp conflict?({:error, %Error{code: :conflict}}), do: true
  defp conflict?(_), do: false

  @doc """
  Moves `from`'s live keys into `to` on a user merge (02 §8.3): a key `to` already has wins, the others are copied
  with new versions while the limits allow (the rest are dropped). Durable and idempotent under `idem:` (default
  random) like `Ket.Shard.merge_user/4`, whose pinned-reply scheme it shares.
  """
  @spec merge(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def merge(env_id, from, to, opts \\ []) do
    idem = Keyword.get_lazy(opts, :idem, fn -> Base.encode16(:crypto.strong_rand_bytes(8)) end)
    o = [durable: true, keep: true]
    {take, merge} = {"kvtake:" <> idem, "kvmerge:" <> idem}

    with {:ok, taken} <-
           Shard.run(shard_key(env_id, from), {State, :take, [now()]}, [{:idem, take} | o]),
         {:ok, _} <-
           Shard.run(shard_key(env_id, to), {State, :absorb, [taken, now()]}, [{:idem, merge} | o]) do
      Shard.run(shard_key(env_id, from), {Shard.State, :forget, [take]}, safe: true)
      Shard.run(shard_key(env_id, to), {Shard.State, :forget, [merge]}, safe: true)
      :ok
    end
  end

  @doc """
  Returns once every write handed to the user's owner so far is committed (a durable no-op). For callers inside an
  app DB transaction, which cannot wait with `durable: true` (the flusher needs the DB): call it after the commit.
  """
  @spec sync(String.t(), String.t()) :: {:ok, :ok} | {:error, Error.t()}
  def sync(env_id, user_id),
    do: Shard.run(shard_key(env_id, user_id), {State, :sync, []}, durable: true, safe: true)

  @doc "Writes a reserved (`$`) key; the entry point for Ket's own features, never for scripts."
  @spec put_reserved(String.t(), String.t(), String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def put_reserved(env_id, user_id, "$" <> _ = key, value, opts \\ []),
    do: set(%Actor{kind: :system, id: "system"}, env_id, user_id, key, value, opts)

  defp read(env_id, user_id, op), do: Shard.read(shard_key(env_id, user_id), op)

  defp write(env_id, user_id, [key | _] = args, opts) do
    result =
      Shard.run(
        shard_key(env_id, user_id),
        {State, :write, args},
        Keyword.take(opts, @write_opts)
      )

    if match?({:ok, _}, result) and String.starts_with?(key, @notify), do: notify(env_id, user_id)
    result
  end

  @doc "The topic of a user's flag-relevant changes (`$flags.` / `$offer.` writes): `{:uflag_changed, env_id, user_id}`."
  @spec flag_topic(String.t(), String.t()) :: String.t()
  def flag_topic(env_id, user_id), do: "uflag:" <> env_id <> ":" <> user_id

  defp notify(env_id, user_id),
    do:
      Phoenix.PubSub.broadcast(
        Ket.PubSub,
        flag_topic(env_id, user_id),
        {:uflag_changed, env_id, user_id}
      )

  defp set_op(value) do
    with true <- json?(value),
         json = Jason.encode!(value),
         true <- byte_size(json) <= @max_value do
      {:ok, {:set, value, byte_size(json)}}
    else
      _ -> invalid("value must be JSON of at most #{@max_value} bytes", "invalid_value")
    end
  end

  defp json?(v) when is_nil(v) or is_boolean(v) or is_number(v), do: true
  defp json?(v) when is_binary(v), do: String.valid?(v)
  defp json?(v) when is_list(v), do: Enum.all?(v, &json?/1)

  defp json?(v) when is_map(v) and not is_struct(v),
    do: Enum.all?(v, fn {k, x} -> is_binary(k) and String.valid?(k) and json?(x) end)

  defp json?(_), do: false

  defp check_user(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> :ok
      :error -> {:error, Error.new(:invalid_id, "user_id must be a usr_ id")}
    end
  end

  defp check_key(_actor, key) when not is_binary(key) or key == "" or byte_size(key) > @max_key,
    do: invalid("key must be 1..#{@max_key} bytes", "invalid_key")

  defp check_key(%Actor{kind: kind}, "$" <> _) when kind != :system,
    do: invalid("keys starting with $ are reserved for Ket", "reserved_key")

  defp check_key(_actor, key),
    do: if(String.valid?(key), do: :ok, else: invalid("key must be UTF-8", "invalid_key"))

  defp check_ttl(nil), do: {:ok, nil}
  defp check_ttl(ttl) when is_integer(ttl) and ttl > 0, do: {:ok, ttl}
  defp check_ttl(_), do: invalid("ttl_ms must be a positive integer", "invalid_ttl")

  defp invalid(message, reason),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}

  defp now, do: System.system_time(:millisecond)

  @doc """
  DSR erasure (06 §5.6.2 `app:user_kv`): empties `user_id`'s User Store keys and per-user shard state (counters,
  values, idem replies) through the user's owners (durable, so a loaded owner never flushes them back), then
  deletes their rows (`user_kv_entries`, `shard_state`). Idempotent. Returns the keys removed.
  """
  @spec erase(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def erase(env_id, user_id) do
    with :ok <- check_user(user_id),
         {:ok, taken} <-
           Shard.run(shard_key(env_id, user_id), {State, :take, [now()]}, durable: true),
         {:ok, _} <- Shard.run({env_id, user_id}, {Shard.State, :take, []}, durable: true) do
      {n, _} =
        Repo.delete_all(from r in Store.Row, where: r.env_id == ^env_id and r.user_id == ^user_id)

      :ok = DB.delete([{env_id, user_id}, shard_key(env_id, user_id)])
      {:ok, max(map_size(taken), n)}
    end
  end

  @doc """
  Retention (06 §5.5.1 `user_kv` inactive days): deletes the User Store keys and the per-user shard state (hook
  counters, idempotency replies) of `env_id`'s users with no write since `before`, `limit` shard rows per
  transaction. Other shard keys (identity partitions, AI conversations) are kept. Returns the shard rows deleted.
  """
  @spec purge_inactive(String.t(), DateTime.t(), pos_integer()) :: non_neg_integer()
  def purge_inactive(env_id, before, limit), do: purge_page(env_id, before, limit, nil, 0)

  defp purge_page(env_id, before, limit, cursor, acc) do
    rows = DB.stale(env_id, before, cursor, limit)
    users = for {{_, s}, enc} <- rows, user_subject?(s), do: {s, enc}
    kv = for {{:kv, user_id}, _} <- users, do: user_id

    {:ok, n} =
      Repo.transact_write(fn ->
        if kv != [] do
          Repo.delete_all(
            from r in Store.Row,
              where: r.env_id == ^env_id and r.user_id in ^kv and r.updated_at < ^before
          )
        end

        {:ok, DB.delete_stale(env_id, Enum.map(users, &elem(&1, 1)), before)}
      end)

    if length(rows) == limit,
      do: purge_page(env_id, before, limit, rows |> List.last() |> elem(1), acc + n),
      else: acc + n
  end

  defp user_subject?({:kv, "usr_" <> _}), do: true
  defp user_subject?("usr_" <> _), do: true
  defp user_subject?(_), do: false
end
