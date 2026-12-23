defmodule Ket.Legal.Jobs.Requests do
  @moduledoc """
  The work around a request from a request page (22 §16): `issue` makes and sends the document a member approved,
  `notify` tells members through an integration that a request waits. Neither names the requester.
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  alias Ket.DataRequests.Mail
  alias Ket.Legal.{Request, RequestFlow, RequestForm, RequestPages}
  alias Ket.{Repo, Tenancy}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id} = args}) do
    case Repo.get(Request, id) do
      nil -> :ok
      r -> run(r, args)
    end
  end

  defp run(r, %{"issue" => true}) do
    case RequestFlow.issue(r) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e.message}
    end
  end

  defp run(%{status: "needs_review"} = r, %{"notify" => name}) do
    p = RequestPages.of(r)

    msg = %{
      title: "Legal request to review",
      text: "#{p.name}: somebody asks for #{r.template}. #{why(r)}",
      severity: "info",
      url: url(p, r),
      dedup_key: r.id,
      action: "trigger"
    }

    case Ket.Integrations.deliver(RequestForm.target(p), name, msg) do
      :ok -> :ok
      # an integration deleted since the page was published
      {:error, %{code: :not_found} = e} -> {:cancel, e.message}
      {:error, e} -> {:error, e.message}
    end
  end

  defp run(_r, _args), do: :ok

  defp why(%{reason: "domain"}), do: "The email domain could not be tied to the company."
  defp why(%{reason: "party"}), do: "It names a customer you have, but from another email domain."
  defp why(%{reason: "failed", error: e}), do: "It could not be sent for signature: #{e}"
  defp why(_), do: "It waits for your approval."

  defp url(p, r) do
    with base when base != "" <- Mail.base(),
         %{} = project <- Tenancy.get_project(p.project_id),
         %{} = org <- Tenancy.get_org(project.org_id),
         %{} = env <- Tenancy.get_environment(p.env_id) do
      "#{base}/#{org.slug}/#{project.slug}/#{env.slug}/compliance/legal?request=#{r.id}"
    else
      _ -> nil
    end
  end
end
