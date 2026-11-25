defmodule Ket.Users.Unmerge do
  @moduledoc """
  Unmerge (02 §8.2): splits a merged-away id from its canonical user.

  1. Writes an `is_deleted = 1` version of the override (new `created_at`, version above every version of the id), so
     the dictionary maps the id to itself at its next refresh, then drops the id from the hot map of every node
     (`Ket.Users.Identity.invalidate/2`), so `canonical/2` and identity processing see the split at once.
  2. Rewrites the id's events back to it, wherever squashes moved them (the reverse of `Ket.Users.Jobs.Squash`), with
     one literal mutation: the rows whose `distinct_id` and id kind derive the id (02 §8.1). The distinct id is the
     override's, or (a `users.merge` or flattened row has none) found among the events of every id it pointed to.
     A squash running meanwhile restores again after its own mutation (`restore_since/2`).

  Steps 1-2 run after the caller's app DB transaction commits (an Op's), so ClickHouse and other nodes never hold it;
  only the reads that answer run inside. Idempotent: when the latest version is already deleted, only step 2 runs
  again, so a caller retries after an error. A step that fails after the commit (ClickHouse down) fails the call,
  but the Op's audit row is already written: it records the request, and the retry completes it.
  Not undone: `user_properties` the squash already moved to the canonical id stay there (the split-off id has none),
  and ids flattened onto the canonical id through the unmerged one (`chain_flatten`) stay merged.
  """
  alias Ket.Error
  alias Ket.Users.{Conn, Identity}

  @doc "Unmerges `user_id` (`usr_`) in `env_id` (`env_`). Opts: `:conn`, `:database` (`Ket.Users.Conn`)."
  @spec unmerge(String.t(), String.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def unmerge(env_id, user_id, opts \\ []) do
    ch = Conn.ch(opts, :write)

    with {:ok, env} <- Conn.uuid(env_id, "env"),
         {:ok, from} <- Conn.uuid(user_id, "usr"),
         {:ok, [to, did | _] = row} <- latest(ch, env, from) do
      source = source(ch, env_id, env, from, user_id, did)
      Ket.Repo.after_commit(fn -> split!(ch, env_id, user_id, {env, from, row}, source) end)

      {:ok, %{user_id: user_id, merged_into: Conn.id(to, "usr"), events_restored: source != nil}}
    end
  end

  @doc false
  # Restores the events of every id unmerged (latest row deleted) since `since_ms` (ClickHouse clock): a squash calls
  # it after its mutations, which may have moved rows an unmerge's restore had already passed.
  def restore_since(ch, since_ms) do
    %{rows: rows} =
      Ket.Analytics.query!(
        {"""
         SELECT toString(env_id), toString(from_user_id), argMax(from_distinct_id, version)
         FROM #{ch.db}.user_id_overrides
         WHERE (env_id, from_user_id) IN (
           SELECT env_id, from_user_id FROM #{ch.db}.user_id_overrides
           WHERE is_deleted = 1 AND created_at >= fromUnixTimestamp64Milli({s:Int64}, 'UTC'))
         GROUP BY env_id, from_user_id HAVING argMax(is_deleted, version) = 1
         """, %{"s" => since_ms}},
        conn: ch.conn
      )

    for [env, from, did] <- rows do
      {env_id, user_id} = {Conn.id(env, "env"), Conn.id(from, "usr")}
      if source = source(ch, env_id, env, from, user_id, did), do: restore!(ch, env, from, source)
    end

    length(rows)
  end

  defp split!(ch, env_id, user_id, {env, from, [to, did, deleted, version, reason]}, source) do
    if deleted == 0, do: tombstone!(ch, env, from, to, did, reason, version)
    # every node's hot map may still hold the merge
    :ok = Identity.invalidate(env_id, [user_id])
    if source, do: restore!(ch, env, from, source)
  end

  defp latest(ch, env, from) do
    %{rows: rows} =
      Ket.Analytics.query!(
        {"""
         SELECT toString(to_user_id), from_distinct_id, is_deleted, version, toString(reason)
         FROM #{ch.db}.user_id_overrides WHERE env_id = {e:UUID} AND from_user_id = {f:UUID}
         ORDER BY version DESC LIMIT 1
         """, %{"e" => env, "f" => from}},
        conn: ch.conn
      )

    case rows do
      [row] -> {:ok, row}
      [] -> {:error, Error.new(:not_found, "user is not merged")}
    end
  end

  # `{distinct_id, kind}` deriving `user_id`, or nil
  defp source(ch, env_id, env, from, user_id, did) do
    derives = fn d, kind -> Ket.ID.derive_user(env_id, kind, d) == user_id end

    case Enum.find([:anonymous, :app_user], &derives.(did, &1)) do
      nil ->
        ch |> candidates(env, from) |> Enum.find(fn {d, kind} -> derives.(d, kind) end)

      kind ->
        {did, kind}
    end
  end

  # the distinct ids on the events of every id `from` ever pointed to
  defp candidates(ch, env, from) do
    Ket.Analytics.query!(
      {"""
       SELECT DISTINCT distinct_id, toUInt8(app_user_id != '') FROM #{ch.db}.events
       WHERE env_id = {e:UUID} AND user_id IN (
         SELECT to_user_id FROM #{ch.db}.user_id_overrides WHERE env_id = {e:UUID} AND from_user_id = {f:UUID})
       """, %{"e" => env, "f" => from}},
      conn: ch.conn
    ).rows
    |> Enum.map(fn [d, app] -> {d, if(app == 1, do: :app_user, else: :anonymous)} end)
  end

  defp tombstone!(ch, env, from, to, did, reason, version) do
    Ket.Analytics.query!(
      {"""
       INSERT INTO #{ch.db}.user_id_overrides
         (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, squashed, is_deleted, created_at)
       SELECT {e:UUID}, {f:UUID}, {t:UUID}, {d:String}, {r:String}, {v:UInt64}, 0, 1, now64(3)
       """,
       %{
         "e" => env,
         "f" => from,
         "t" => to,
         "d" => did,
         "r" => reason,
         # versions are epoch µs of the decision (02 §7.1)
         "v" => max(System.os_time(:microsecond), version + 1)
       }},
      conn: ch.conn
    )
  end

  # literals only: a mutation must be deterministic on every replica (02 §8.4). Every row of `(distinct_id, kind)`
  # derives `from`, whichever id a squash moved it to.
  defp restore!(ch, env, from, {did, kind}) do
    app = if kind == :app_user, do: 1, else: 0

    Ket.Analytics.query!(
      {"ALTER TABLE #{ch.db}.events UPDATE user_id = toUUID('#{from}') WHERE env_id = toUUID('#{env}') " <>
         "AND distinct_id = #{Conn.lit(did)} AND (app_user_id != '') = #{app} AND user_id != toUUID('#{from}')",
       %{}},
      conn: ch.conn,
      settings: [mutations_sync: 0]
    )

    # the restored events change insight results again (the squash path calls this without `invalidate/2`)
    Identity.overrides_changed(env)
  end
end
