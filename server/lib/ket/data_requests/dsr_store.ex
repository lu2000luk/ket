defmodule Ket.DataRequests.DSRStore do
  @moduledoc """
  DSR store `app:dsr_submissions` (14 §20): the data request form submissions matched to the person, or made as one of
  their app user ids. Export writes them decrypted, with the uploaded files. Erasure redacts the finished ones
  (`Submissions.redact/1`); a submission whose request is still open (the erasure being processed is one) keeps what
  answering it needs, until it ends.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.DataRequests.{Submission, Submissions}
  alias Ket.Repo

  @impl true
  def name, do: "app:dsr_submissions"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(dsr_submissions)

  @impl true
  def export(%Subject{} = s, sink) do
    rows = Repo.all(of(Submission, s))

    :ok =
      ExportSink.write(
        sink,
        name(),
        for x <- rows do
          x
          |> Submissions.object()
          |> Map.merge(%{
            identity: Submissions.identity(x),
            answers: Submissions.answers(x),
            messages: Submissions.messages(x)
          })
        end
      )

    keys = for x <- rows, f <- x.files, do: f["key"]
    with {:ok, _} <- ExportSink.add_objects(sink, keys), do: {:ok, length(rows)}
  end

  @impl true
  def erase(subjects, _opts) do
    subjects
    |> Enum.flat_map(&Repo.all(of(Submissions.finished(), &1)))
    |> Enum.reduce_while({:ok, 0}, fn x, {:ok, n} ->
      case Submissions.redact(x) do
        {:ok, _} -> {:cont, {:ok, n + 1}}
        e -> {:halt, e}
      end
    end)
  end

  @impl true
  def verify(s, _opts), do: {:ok, Repo.aggregate(of(Submissions.finished(), s), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp of(q, %Subject{env_id: env} = s) do
    people = Enum.map(s.user_ids, &Submissions.person_hash(env, &1))
    typed = Enum.map(s.app_user_ids, &Subject.hash(env, "app_user_id:", &1))

    from(x in q,
      where: x.env_id == ^env and (x.person_hash in ^people or x.subject_hash in ^typed)
    )
  end
end
