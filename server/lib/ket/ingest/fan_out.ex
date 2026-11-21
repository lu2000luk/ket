defmodule Ket.Ingest.FanOut do
  @moduledoc """
  Post-WAL fan-out contracts (02 §6.9), no-ops until their owners land.

    * `sync/2` runs after the WAL fsync and before the 200: sync event hooks (R-5, `Ket.Shard.dispatch_events/4`
      with a deadline). Return `nil`, or the `%{ok:, timed_out:, failed:}` map the response reports as `hooks`.
    * `after_ack/2` runs in the request process after the response is sent: background hooks,
      `Ket.Shard.record_activity/2`, the tail, and identity processing (`Ket.Users.Identity.process/3`; each
      `:conflict` result counts the ingestion warning `identify_conflict` on its event name). The batchers are not
      fed from here: the WAL log notifies them after each fsync (`{:wal_committed, from, to}`, `Ket.Ingest.Batcher`).

  `ctx` is `%{env_id, key_id, key_kind, batch_id, received_at, import?}`; `events` are the accepted normalized events,
  each ending in `identity_verified` (`Ket.Ingest`), or their WAL form `{event, columns}` (`after_ack/2`, so the
  tail shows promoted columns): while `Ket.Keys.require_verified_identity?/1` is on, an unverified
  event must not change or disclose User Store, computed or per-user flag state; `$identify` merges still happen,
  flagged (01 §4.7).
  """
  alias Ket.Ingest.{Tail, Warnings}
  alias Ket.Users.Identity

  @spec sync(map(), [Ket.Ingest.event()]) ::
          nil | %{ok: integer(), timed_out: integer(), failed: integer()}
  def sync(_ctx, _events), do: nil

  @spec after_ack(map(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) :: :ok
  def after_ack(ctx, rows) do
    events = Enum.map(rows, &plain/1)

    # identity merges (02 §8.3); failures are counted and logged there, the reconcile replay repairs them
    case Identity.process(ctx.env_id, events, ctx) do
      {:ok, results} -> conflicts(ctx.env_id, results)
      _ -> :ok
    end

    Tail.publish(ctx.env_id, rows)
  end

  defp plain({ev, %{}}), do: ev
  defp plain(ev), do: ev

  # an alias of the event's own anonymous id follows the identify rule, so every conflict is an identify one
  defp conflicts(env_id, results) do
    case Enum.count(results, &(&1.status == :conflict)) do
      0 -> :ok
      n -> Warnings.record(env_id, :identify_conflict, "$identify", n)
    end
  end
end
