defmodule Ket.Ingest.FanOut do
  @moduledoc """
  Post-WAL fan-out contracts (02 §6.9), no-ops until their owners land.

    * `sync/2` runs after the WAL fsync and before the 200: sync event hooks (R-5, `Ket.Shard.dispatch_events/4`
      with a deadline). Return `nil`, or the `%{ok:, timed_out:, failed:}` map the response reports as `hooks`.
    * `after_ack/2` runs in the request process after the response is sent: background hooks (of events without
      a sync hook; the others went with `sync/2`),
      `Ket.Shard.record_activity/2`, the tail, the configured `observers` (modules with `observe(ctx, events)`,
      e.g. `Ket.Messaging.InApp` for `$message_*` events, 05 §11.6), and identity processing (`Ket.Users.Identity.process/3`; each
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

  @spec sync(map(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) ::
          nil | %{ok: integer(), timed_out: integer(), failed: integer()}
  def sync(ctx, rows) do
    case event_hooks() do
      nil -> nil
      hooks -> hooks.sync(ctx, rows)
    end
  end

  @spec after_ack(map(), [Ket.Ingest.event() | {Ket.Ingest.event(), map()}]) :: :ok
  def after_ack(ctx, rows) do
    events = Enum.map(rows, &plain/1)

    # identity merges (02 §8.3); failures are counted and logged there, the reconcile replay repairs them
    case Identity.process(ctx.env_id, events, ctx) do
      {:ok, results} -> conflicts(ctx.env_id, results)
      _ -> :ok
    end

    if hooks = event_hooks(), do: hooks.background(ctx, rows)
    if journeys = config()[:journeys], do: journeys.handle(ctx, rows)
    for o <- observers(), do: o.observe(ctx, events)
    Tail.publish(ctx.env_id, rows)
  end

  # `config :ket, Ket.Ingest.FanOut, event_hooks: Ket.Scripts.EventHooks, journeys: Ket.Messaging.Journeys.Triggers`
  # (03 §6.3, 05 §11.2): configured, since those contexts depend on ingest (they append events), not the other way round
  defp event_hooks, do: config()[:event_hooks]
  defp config, do: Application.get_env(:ket, __MODULE__, [])

  # `observers: [Ket.Messaging.InApp]`: configured for the same reason (those contexts depend on ingest)
  defp observers, do: Application.get_env(:ket, __MODULE__, [])[:observers] || []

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
