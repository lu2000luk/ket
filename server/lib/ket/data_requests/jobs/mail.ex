defmodule Ket.DataRequests.Jobs.Mail do
  @moduledoc """
  Sends one message to a requester (`Ket.DataRequests.Mail.deliver/5`). The arguments name the submission and the
  message, never an address or a secret: both are read and made here.
  """
  use Oban.Worker, queue: :default, max_attempts: 8

  alias Ket.DataRequests.{Forms, Mail, Submission, Submissions}

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: n}), do: min(15 * Integer.pow(2, n), 1_800)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id, "kind" => kind} = args, attempt: attempt}) do
    case Ket.Repo.get(Submission, id) do
      nil -> :ok
      s -> Mail.deliver(Forms.of(s), s, kind, extra(s, kind, args["extra"] || %{}), attempt == 1)
    end
  end

  # what a member wrote stays in the sealed thread, not in the job
  defp extra(s, "needs_info", extra) do
    message =
      s
      |> Submissions.messages()
      |> Enum.filter(&(&1["from"] == "member"))
      |> List.last(%{})

    Map.put(extra, "message", message["text"])
  end

  defp extra(_s, _kind, extra), do: extra
end
