defmodule Ket.DataRequests.Jobs.Notify do
  @moduledoc """
  Tells members about a submission that waits for them: a message through one of the form's `routing.notify`
  integrations, or `dsr.overdue` 7 days before its deadline and at it (`stage`). Neither names the requester.
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  alias Ket.DataRequests.{Forms, Mail, Submission, Submissions}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id} = args}) do
    case Ket.Repo.get(Submission, id) do
      nil -> :ok
      %{status: st} when st not in ~w(verified needs_review) -> :ok
      s -> notify(s, args)
    end
  end

  defp notify(s, %{"stage" => stage}), do: Submissions.overdue(s, stage)

  defp notify(s, %{"integration" => name}) do
    f = Forms.of(s)
    target = %{org_id: f.org_id, project_id: f.project_id, env_id: f.env_id}

    msg = %{
      title: "Privacy request to review: #{s.request_type}",
      text:
        "#{f.name}: #{s.reason || "a verified request"}. Due #{DateTime.to_date(s.deadline_at)}.",
      severity: "info",
      url: if(Mail.base() != "", do: Mail.base() <> "/compliance/dsr?submission=" <> s.id),
      dedup_key: s.id,
      action: "trigger"
    }

    case Ket.Integrations.deliver(target, name, msg) do
      :ok -> :ok
      # an integration deleted since the form was published
      {:error, %{code: :not_found} = e} -> {:cancel, e.message}
      {:error, e} -> {:error, e.message}
    end
  end
end
