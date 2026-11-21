defmodule Ket.Users.Unmerge do
  @moduledoc """
  Unmerge (02 §8.2): splits a merged-away id from its canonical user.

  1. Writes an `is_deleted = 1` version of the override (new `created_at`, version above every version of the id), so
     the dictionary maps the id to itself at its next refresh, then drops the id from the hot map of every node
     (`Ket.Users.Identity.invalidate/2`), so `canonical/2` and identity processing see the split at once.
  2. Rewrites the events the squash already moved back to the id, with one literal mutation (the reverse of
     `Ket.Users.Jobs.Squash`): rows of the canonical id whose `distinct_id` and id kind derive the unmerged id (02 §8.1).

  Idempotent: when the latest version is already deleted, only step 2 runs again, so a caller retries after an error.
  Not undone: `user_properties` the squash already copied to the canonical id stay there, and ids flattened onto the
  canonical id through the unmerged one (`chain_flatten`) stay merged.
  """
  alias Ket.Error
  alias Ket.Users.{Conn, Identity}

  @doc "Unmerges `user_id` (`usr_`) in `env_id` (`env_`). Opts: `:conn`, `:database` (`Ket.Users.Conn`)."
  @spec unmerge(String.t(), String.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def unmerge(env_id, user_id, opts \\ []) do
    ch = Conn.ch(opts, Ket.CH.Write)

    with {:ok, env} <- Conn.uuid(env_id, "env"),
         {:ok, from} <- Conn.uuid(user_id, "usr"),
         {:ok, [to, did, deleted, version, reason]} <- latest(ch, env, from) do
      if deleted == 0, do: tombstone!(ch, env, from, to, did, reason, version)
      # every node's hot map may still hold the merge
      :ok = Identity.invalidate(env_id, [user_id])
      kind = Enum.find([:anonymous, :app_user], &(Ket.ID.derive_user(env_id, &1, did) == user_id))
      if kind, do: restore!(ch, env, from, to, did, kind)

      {:ok, %{user_id: user_id, merged_into: Conn.id(to, "usr"), events_restored: kind != nil}}
    end
  end

  defp latest(ch, env, from) do
    %{rows: rows} =
      Ch.query!(
        ch.conn,
        """
        SELECT toString(to_user_id), from_distinct_id, is_deleted, version, toString(reason)
        FROM #{ch.db}.user_id_overrides WHERE env_id = {e:UUID} AND from_user_id = {f:UUID}
        ORDER BY version DESC LIMIT 1
        """,
        %{"e" => env, "f" => from}
      )

    case rows do
      [row] -> {:ok, row}
      [] -> {:error, Error.new(:not_found, "user is not merged")}
    end
  end

  defp tombstone!(ch, env, from, to, did, reason, version) do
    Ch.query!(
      ch.conn,
      """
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
      }
    )
  end

  # literals only: a mutation must be deterministic on every replica (02 §8.4)
  defp restore!(ch, env, from, to, did, kind) do
    app = if kind == :app_user, do: 1, else: 0

    Ch.query!(
      ch.conn,
      "ALTER TABLE #{ch.db}.events UPDATE user_id = toUUID('#{from}') WHERE env_id = toUUID('#{env}') " <>
        "AND user_id = toUUID('#{to}') AND distinct_id = #{Conn.lit(did)} AND (app_user_id != '') = #{app}",
      %{},
      settings: [mutations_sync: 0]
    )
  end
end
