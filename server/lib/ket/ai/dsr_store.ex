defmodule Ket.AI.DSRStore do
  @moduledoc """
  DSR store `app:ai_conversations` (06 §5.6.2, 04 §12.3): the person's AI conversation rows (and their shard state)
  and the link of their long-running AI jobs. Erasure deletes the conversations and clears `ai_jobs.user_id` (the
  job rows are operational records of the install's spend; their outputs are model output, not the person's).
  The request rows, bodies and spend are `ch:ai_requests`.
  shortcut: a conversation still active at its shard owner can be written back by the conversation writer; the
  SweepLate re-run (24 h later) deletes it again.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.AI.{Conversation, Job}
  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Repo
  alias Ket.Shard.Store.DB, as: ShardDB

  @impl true
  def name, do: "app:ai_conversations"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(ai_conversations ai_jobs)

  @impl true
  def export(%Subject{} = s, sink) do
    convs =
      for c <- Repo.all(conversations(s)),
          do:
            Map.take(
              c,
              ~w(id external_id user_id metadata turns messages tokens_in tokens_out cost_micros
                           first_seen_at last_seen_at ended_at)a
            )

    jobs =
      for j <- Repo.all(jobs(s)),
          do: Map.take(j, ~w(id user_id api_type model status inserted_at completed_at)a)

    :ok = ExportSink.write(sink, "app:ai_conversations.conversations", convs)
    :ok = ExportSink.write(sink, "app:ai_conversations.jobs", jobs)
    {:ok, length(convs) + length(jobs)}
  end

  @impl true
  def erase(subjects, _opts) do
    {:ok,
     Enum.sum_by(subjects, fn s ->
       ids = Repo.all(from(c in conversations(s), select: c.id))
       :ok = ShardDB.delete(for id <- ids, do: {s.env_id, {:cnv, id}})
       {n, _} = Repo.delete_all(from(c in Conversation, where: c.id in ^ids))
       {j, _} = Repo.update_all(jobs(s), set: [user_id: nil])
       n + j
     end)}
  end

  @impl true
  def verify(s, _opts),
    do: {:ok, Repo.aggregate(conversations(s), :count) + Repo.aggregate(jobs(s), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp conversations(s),
    do: from(c in Conversation, where: c.env_id == ^s.env_id and c.user_id in ^s.user_ids)

  defp jobs(s), do: from(j in Job, where: j.env_id == ^s.env_id and j.user_id in ^s.user_ids)
end
