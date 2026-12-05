defmodule Ket.Storage.GC do
  @moduledoc """
  The object garbage-collection hold of a backup run (13 §4 step 1): while a row of `storage_gc_holds` exists,
  `Ket.Storage.delete/1` records the key in `storage_deferred_deletes` instead of deleting, so every object a
  backup's snapshot references is still there when it is copied. Releasing the last hold runs the deferred
  deletes, except for a key that was written again after its delete was deferred (its file is newer).

  The holds live in the app DB, so every node defers. A node reads them at most every 2 s (`held?/0` sits on
  every delete): the node that took the hold knows it at once.
  shortcut: another node may delete for up to 2 s after a hold is taken; a backup lists such an object as
  `missing` (13 §4 step 4), so move the flag to PubSub if that ever shows in practice.
  """
  import Ecto.Query, only: [from: 2]

  @cache {__MODULE__, :held}
  @ttl_ms 2_000
  # a run refreshes its hold every minute (`touch/1`): one not refreshed for 15 min belongs to a dead run
  @stale_ms 900_000

  @doc "Takes the hold for `holder`."
  @spec hold(String.t()) :: :ok
  def hold(holder) do
    Ket.Repo.insert_all("storage_gc_holds", [%{holder: holder, held_at_ms: now()}],
      on_conflict: :nothing,
      conflict_target: [:holder]
    )

    :persistent_term.put(@cache, {now(), true})
    :ok
  end

  @doc "Refreshes `holder`'s hold (the run's heartbeat)."
  @spec touch(String.t()) :: :ok
  def touch(holder) do
    Ket.Repo.update_all(from(h in "storage_gc_holds", where: h.holder == ^holder),
      set: [held_at_ms: now()]
    )

    :ok
  end

  @doc "True while some live hold exists (cached for 2 s; false without an app DB)."
  @spec held?() :: boolean
  def held? do
    case :persistent_term.get(@cache, nil) do
      {at, held} when is_boolean(held) ->
        if now() - at < @ttl_ms, do: held, else: refresh()

      _ ->
        refresh()
    end
  end

  defp refresh do
    held = live_holds() > 0
    :persistent_term.put(@cache, {now(), held})
    held
  end

  defp live_holds do
    cutoff = now() - @stale_ms
    Ket.Repo.aggregate(from(h in "storage_gc_holds", where: h.held_at_ms > ^cutoff), :count)
  rescue
    # no app DB (a CLI process) or not migrated yet: nothing holds
    _ -> 0
  catch
    :exit, _ -> 0
  end

  @doc "Records a deferred delete of `key`."
  @spec defer(String.t()) :: :ok
  def defer(key) do
    Ket.Repo.insert_all("storage_deferred_deletes", [%{key: key, deferred_at_ms: now()}],
      on_conflict: :nothing,
      conflict_target: [:key]
    )

    :ok
  end

  @doc """
  Drops `holder`'s hold; when no live hold remains, runs the deferred deletes through `delete` (a key whose
  `mtime_ms` is at or after its deferral second is kept). Returns the number of deletes run.
  """
  @spec release(String.t(), (String.t() -> term), (String.t() -> integer | nil)) ::
          non_neg_integer
  def release(holder, delete, mtime_ms) do
    Ket.Repo.delete_all(from(h in "storage_gc_holds", where: h.holder == ^holder))

    if refresh(), do: 0, else: drain(delete, mtime_ms)
  end

  defp drain(delete, mtime_ms) do
    rows =
      Ket.Repo.all(
        from(d in "storage_deferred_deletes", select: {d.key, d.deferred_at_ms}, limit: 10_000)
      )

    done = Enum.count(rows, &run_deferred(&1, delete, mtime_ms))
    if length(rows) == 10_000, do: done + drain(delete, mtime_ms), else: done
  end

  defp run_deferred({key, at}, delete, mtime_ms) do
    rewritten = (mtime_ms.(key) || 0) >= div(at, 1000) * 1000
    unless rewritten, do: delete.(key)
    Ket.Repo.delete_all(from(d in "storage_deferred_deletes", where: d.key == ^key))
    not rewritten
  end

  defp now, do: System.os_time(:millisecond)
end
