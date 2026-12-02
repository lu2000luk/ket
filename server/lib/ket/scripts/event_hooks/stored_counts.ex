defmodule Ket.Scripts.EventHooks.StoredCounts do
  @moduledoc """
  The default counter bootstrap of `Ket.Scripts.EventHooks` (03 §19): a user's stored count of each event name, from
  ClickHouse `user_event_counts` on the `:read` pool, at most 200 ms; on any failure the names count 0.
  Asked once per (user, event name) whose shard counter does not exist yet.
  """
  @behaviour Ket.Scripts.EventHooks

  @timeout_ms 200

  # shortcut: by the derived user id (not merge-canonical), and events of the batch being dispatched that the batcher
  # already stored are counted here too (off by at most the batch); exclude by uuid from `events` if that matters
  @sql """
  SELECT event, toInt64(sum(count)) FROM user_event_counts
  WHERE env_id = {env:UUID} AND user_id = {user:UUID} AND event IN {names:Array(String)}
  GROUP BY event
  """

  @impl true
  def event_counts(env_id, user_id, names) do
    with {:ok, env} <- uuid(env_id, "env"),
         {:ok, user} <- uuid(user_id, "usr"),
         {:ok, %{rows: rows}} <-
           Ket.Analytics.query({@sql, %{"env" => env, "user" => user, "names" => names}},
             conn: :read,
             timeout: @timeout_ms
           ) do
      Map.new(rows, fn [event, n] -> {event, n} end)
    else
      _ -> %{}
    end
  catch
    :exit, _ -> %{}
  end

  defp uuid(id, prefix) do
    case Ket.ID.decode(id, prefix) do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> :error
    end
  end
end
