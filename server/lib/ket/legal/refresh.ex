defmodule Ket.Legal.Refresh do
  @moduledoc """
  The daily check of published documents (22 §13.2, §13.4): when the facts a public text prints changed since its
  version was rendered, the owners and admins of the org get one mail and `legal_document.facts_changed` fires, once per
  change. The sub-processor document also gets its next version rendered, with the changes as its note, ready to publish;
  nothing is published by itself, and a document somebody is editing is left alone. While nothing can send mail, the
  mail waits for the first check that can.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Actor, Error, Repo, Tenancy, Webhooks}
  alias Ket.Legal.{Document, Documents, Jobs, Mail, Notices, Publishing}

  # ends the digest in `facts_notified` of a change that is announced but could not be mailed yet
  @unmailed ":unmailed"

  @doc "Checks every published document of the install."
  @spec run() :: :ok
  def run do
    from(d in Document, where: not is_nil(d.published_version))
    |> Repo.all()
    |> Enum.group_by(& &1.project_id)
    |> Enum.each(fn {project_id, documents} ->
      safely(project_id, fn -> project(project_id, documents) end)
    end)
  end

  # one project or document that fails does not stop the others
  defp safely(what, fun) do
    fun.()
  rescue
    e -> Logger.error("legal facts check of #{what} failed: #{Exception.message(e)}")
  end

  defp project(project_id, documents) do
    with %{deleted_at: nil, org_id: org_id} <- Tenancy.get_project(project_id) do
      now = Publishing.facts(org_id, project_id, documents)
      for d <- documents, do: safely(d.number, check(d, org_id, now))
    end

    :ok
  end

  defp check(d, org_id, now),
    do: fn -> compare(d, org_id, Publishing.stale(d, now)) end

  defp compare(d, _org, []), do: if(d.facts_notified, do: mark(d, nil))

  defp compare(d, org_id, changes) do
    digest =
      changes
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    lines = changes |> Notices.briefs() |> Notices.lines(%{}, nil)

    cond do
      d.facts_notified == digest -> :ok
      d.facts_notified == digest <> @unmailed -> mail_later(d, org_id, digest, lines)
      true -> announce(d, org_id, changes, digest, lines)
    end
  end

  # compare-and-set: one node announces it, and not what was edited or published since it was read. `updated_at` stays:
  # nothing of the document changed
  defp mark(d, digest) do
    q = from(x in Document, where: x.id == ^d.id and x.updated_at == ^d.updated_at)

    q =
      if d.facts_notified,
        do: from(x in q, where: x.facts_notified == ^d.facts_notified),
        else: from(x in q, where: is_nil(x.facts_notified))

    case Repo.update_all(q, set: [facts_notified: digest]) do
      {1, _} -> :ok
      _ -> {:error, Error.new(:conflict, "#{d.number} changed meanwhile: checked again tomorrow")}
    end
  end

  # the draft is built first (slow); then mark, draft, webhook and mails are one transaction, so a crash loses none
  defp announce(d, org_id, changes, digest, lines) do
    made = draft(d, org_id)
    mail? = Mail.ready(d.env_id) == :ok
    digest = if mail?, do: digest, else: digest <> @unmailed

    write = fn ->
      with :ok <- mark(d, digest),
           {:ok, d, version} <- add(d, made[:built], lines) do
        fire(d, org_id, changes, version)
        made = %{version: version, problem: made[:problem]}
        {:ok, mail? && mail(d, org_id, lines, made)}
      end
    end

    logged(Documents.or_discard(made[:built], fn -> Repo.transact_write(write) end))
  end

  # announced while nothing could send mail
  defp mail_later(d, org_id, digest, lines) do
    drafted? = d.status == "ready" and d.current_version > d.published_version and own?(d)

    write = fn ->
      with :ok <- mark(d, digest) do
        {:ok, mail(d, org_id, lines, %{version: if(drafted?, do: d.current_version)})}
      end
    end

    if Mail.ready(d.env_id) == :ok, do: logged(Repo.transact_write(write))
  end

  defp logged({:error, %{message: m}}), do: Logger.info("legal facts check: #{m}")
  defp logged(_), do: :ok

  # the next version of the list; a draft of a member, or one this job made that nobody published, is replaced only when
  # its text is this job's
  defp draft(%{type: "subprocessors", status: s} = d, org_id)
       when s in ~w(published ready) do
    if s == "published" or own?(d) do
      case Documents.build(d, %{org_id: org_id, project_id: d.project_id}) do
        {:ok, built} -> %{built: built}
        {:error, e} -> %{problem: e.message}
      end
    else
      %{}
    end
  end

  defp draft(_d, _org), do: %{}

  defp add(d, nil, _lines), do: {:ok, d, nil}

  defp add(d, built, lines) do
    attrs = %{note: String.slice(lines, 0, 500), by: nil}
    with {:ok, {d, v}} <- Documents.add_version(d, built, attrs), do: {:ok, d, v.version}
  end

  defp own?(d) do
    match?({:ok, %{created_by: nil}}, Documents.version(d, nil))
  end

  defp fire(d, org_id, changes, version) do
    Webhooks.enqueue_org(
      "legal_document.facts_changed",
      org_id,
      %Actor{kind: :system},
      d
      |> Ket.Legal.event()
      |> Map.merge(%{
        published_version: d.published_version,
        draft_version: version,
        changes: Enum.map(changes, &Map.take(&1, [:section, :item, :change]))
      })
    )
  end

  defp mail(d, org_id, lines, made) do
    args =
      made
      |> Map.reject(fn {_, v} -> v == nil end)
      |> Map.merge(%{kind: "facts", document_id: d.id, changes: lines})

    for %{member: m, role: role} <- Tenancy.list_org_members(org_id),
        role in ~w(owner admin),
        do: Jobs.Mail.enqueue(Map.put(args, :member_id, m.id))
  end
end
