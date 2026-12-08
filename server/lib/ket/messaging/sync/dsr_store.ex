defmodule Ket.Messaging.Sync.DSRStore do
  @moduledoc """
  DSR store `app:audience_sync_members` (06 §5.6.2, 05 §14.3 step 5): the person's CRM sync state rows. Erasure
  marks them (`dsr`, hashes cleared) and queues a DSR-only run of each sync at once, which deletes the remote
  records Ket created, removes the membership of the others and keeps each row only as an erasure tombstone (no
  remote id or hashes) until the user leaves the cohort, so the erased user is not synced again. Verify counts the rows not yet marked. Export lists the syncs and remote ids.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Messaging.Sync
  alias Ket.Messaging.Sync.Member
  alias Ket.Repo

  @impl true
  def name, do: "app:audience_sync_members"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(audience_sync_members)

  @impl true
  def export(%Subject{} = s, sink) do
    rows =
      for m <- Repo.all(query(s)),
          do: Map.take(m, [:sync_id, :user_id, :remote_id, :ket_created, :dsr, :updated_at])

    :ok = ExportSink.write(sink, name(), rows)
    {:ok, length(rows)}
  end

  @impl true
  def erase(subjects, _opts) do
    Enum.reduce(subjects, {:ok, 0}, fn s, {:ok, n} ->
      syncs = Repo.all(from m in query(s), where: not m.dsr, select: m.sync_id, distinct: true)

      {k, _} =
        Repo.update_all(from(m in query(s), where: not m.dsr),
          set: [dsr: true, id_hash: "", props_hash: 0]
        )

      Sync.enqueue_dsr(syncs)
      {:ok, n + k}
    end)
  end

  @impl true
  def verify(s, _opts), do: {:ok, Repo.aggregate(from(m in query(s), where: not m.dsr), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp query(%Subject{env_id: env, user_ids: ids}),
    do: from(m in Member, where: m.env_id == ^env and m.user_id in ^ids)
end
