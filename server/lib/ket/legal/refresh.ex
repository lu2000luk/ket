defmodule Ket.Legal.Refresh do
  @moduledoc """
  The daily check of published documents (22 §13.2, §13.4): when the facts a public text prints changed since its
  version was rendered, the owners and admins of the org get one mail and `legal_document.facts_changed` fires, once per
  change. The sub-processor document also gets its next version rendered, with the changes as its note, ready to publish;
  nothing is published by itself, and a document somebody is editing is left alone.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Actor, Repo, Tenancy, Webhooks}
  alias Ket.Legal.{Document, Documents, Jobs, Mail, Notices, Publishing}

  @doc "Checks every published document of the install."
  @spec run() :: :ok
  def run do
    from(d in Document, where: not is_nil(d.published_version))
    |> Repo.all()
    |> Enum.group_by(& &1.project_id)
    |> Enum.each(fn {project_id, documents} ->
      # one project that fails does not stop the others
      try do
        project(project_id, documents)
      rescue
        e -> Logger.error("legal facts check of #{project_id} failed: #{Exception.message(e)}")
      end
    end)
  end

  defp project(project_id, documents) do
    with %{deleted_at: nil, org_id: org_id} <- Tenancy.get_project(project_id) do
      now = Publishing.facts(org_id, project_id, documents)
      for d <- documents, do: check(d, org_id, Publishing.stale(d, now))
    end

    :ok
  end

  defp check(d, _org, []), do: if(d.facts_notified, do: mark(d, nil))

  defp check(d, org_id, changes) do
    digest =
      changes
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    if d.facts_notified != digest and mark(d, digest) do
      lines = changes |> Notices.briefs() |> Notices.lines(%{}, nil)
      d = Repo.get!(Document, d.id)
      announce(d, org_id, changes, lines, draft(d, org_id, lines))
    end
  end

  # compare-and-set: one node announces it. `updated_at` stays: nothing of the document changed
  defp mark(d, digest) do
    q = from(x in Document, where: x.id == ^d.id)

    q =
      if d.facts_notified,
        do: from(x in q, where: x.facts_notified == ^d.facts_notified),
        else: from(x in q, where: is_nil(x.facts_notified))

    {n, _} = Repo.update_all(q, set: [facts_notified: digest])
    n == 1
  end

  # the next version of the list; a draft of a member, or one this job made that nobody published, is replaced only when
  # its text is this job's
  defp draft(%{type: "subprocessors", status: s} = d, org_id, lines)
       when s in ~w(published ready) do
    if s == "published" or own?(d), do: redraft(d, org_id, lines), else: %{}
  end

  defp draft(_d, _org, _lines), do: %{}

  defp redraft(d, org_id, lines) do
    attrs = %{note: String.slice(lines, 0, 500), by: nil}

    with {:ok, built} <- Documents.build(d, %{org_id: org_id, project_id: d.project_id}),
         {:ok, {_, v}} <- Documents.or_discard(built, fn -> add(d, built, attrs) end) do
      %{version: v.version}
    else
      {:error, e} -> %{problem: e.message}
    end
  end

  defp add(d, built, attrs),
    do: Repo.transact_write(fn -> Documents.add_version(d, built, attrs) end)

  defp own?(d) do
    match?({:ok, %{created_by: nil}}, Documents.version(d, nil))
  end

  defp announce(d, org_id, changes, lines, made) do
    Webhooks.enqueue_org(
      "legal_document.facts_changed",
      org_id,
      %Actor{kind: :system},
      d
      |> Ket.Legal.event()
      |> Map.merge(%{
        published_version: d.published_version,
        draft_version: made[:version],
        changes: Enum.map(changes, &Map.take(&1, [:section, :item, :change]))
      })
    )

    if Mail.ready(d.env_id) == :ok do
      for %{member: m, role: role} <- Tenancy.list_org_members(org_id), role in ~w(owner admin) do
        Jobs.Mail.enqueue(
          Map.merge(made, %{kind: "facts", document_id: d.id, member_id: m.id, changes: lines})
        )
      end
    end
  end
end
