defmodule Ket.Legal.Notices do
  @moduledoc """
  Sub-processor change notices (22 §13.2, GDPR Art 28(2)): `plan/2` compares the current version of the project's
  sub-processor document with the list customers were told of last and lists who has to know; `send/4` publishes the version,
  stores the notice on it and queues one mail per recipient: every confirmed subscriber (`Ket.Legal.Subscribers`) and
  the contacts of every party with a DPA that is ready or signed, unless the party has notices off. A party without
  contacts gets it at its signatory's address, and one address gets one mail.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo, Webhooks}

  alias Ket.Legal.{
    Copy,
    Document,
    Documents,
    DocumentVersion,
    Facts,
    Jobs,
    Mail,
    Parties,
    Party,
    Publishing,
    Subscriber,
    Tokens
  }

  @sections ~w(subprocessors infrastructure)

  @doc "The project's sub-processor document: the named one, else the published one, else the newest."
  @spec document(String.t(), String.t() | nil) :: {:ok, Document.t()} | {:error, Error.t()}
  def document(project_id, ref) when is_binary(ref) do
    case Documents.get(project_id, ref) do
      {:ok, %{type: "subprocessors"} = d} ->
        {:ok, d}

      {:ok, d} ->
        {:error,
         Error.new(:invalid_input, "#{d.number} is a #{d.type}: pass the sub-processor document")}

      e ->
        e
    end
  end

  def document(project_id, nil) do
    found =
      from(d in Document,
        where:
          d.project_id == ^project_id and d.type == "subprocessors" and
            d.status not in ~w(archived void)
      )
      |> Repo.all()
      |> Enum.sort_by(
        &{&1.published_version == nil, -DateTime.to_unix(&1.inserted_at, :microsecond)}
      )

    case found do
      [d | _] ->
        {:ok, d}

      [] ->
        {:error,
         Error.new(
           :not_found,
           "the project has no sub-processor document: create one with legal_documents.create, template ket-subprocessors"
         )}
    end
  end

  @doc """
  The version whose list customers know, before the current one of `d`: the newest announced one, else the first that was
  public, or nil. A version published without a notice in between told nobody, so its changes are still to announce.
  """
  @spec before(Document.t()) :: DocumentVersion.t() | nil
  def before(d) do
    public =
      from(v in DocumentVersion,
        where:
          v.document_id == ^d.id and v.version < ^d.current_version and not is_nil(v.published_at),
        limit: 1
      )

    Repo.one(from(v in public, where: not is_nil(v.notice), order_by: [desc: v.version])) ||
      Repo.one(from(v in public, order_by: v.version))
  end

  @doc "The sub-processor changes between two snapshots."
  @spec changes(map() | nil, map() | nil) :: [map()]
  def changes(old, new),
    do: old |> Facts.diff(new || %{}) |> Enum.filter(&(&1.section in @sections))

  @doc """
  What `send/4` would do for the current version of `d`: `%{version, changes, recipients}`, or why there is nothing to
  announce. `opts`: `subscribers`, `parties` (default true).
  """
  @spec plan(Document.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def plan(d, opts) do
    with :ok <- rendered(d),
         {:ok, v} <- Documents.version(d, nil),
         :ok <- once(d, v),
         %DocumentVersion{} = old <- before(d) || first(d),
         [_ | _] = changes <- changes(old.facts, v.facts) do
      {:ok, %{version: v, changes: changes, recipients: recipients(d.project_id, opts)}}
    else
      [] ->
        {:error,
         Error.new(
           :conflict,
           "version #{d.current_version} of #{d.number} has the same sub-processors as the list customers know: publish it with legal_documents.publish"
         )}

      e ->
        e
    end
  end

  defp rendered(%{status: s}) when s in ~w(ready published), do: :ok

  defp rendered(d),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{d.number} is #{d.status}: render it (legal_documents.render) before announcing it"
       )}

  defp once(d, %{notice: %{"sent_at" => at}} = v),
    do:
      {:error,
       Error.new(
         :conflict,
         "version #{v.version} of #{d.number} was announced on #{String.slice(at, 0, 10)}: render a new version after the next change"
       )}

  defp once(_, _), do: :ok

  defp first(d),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{d.number} was never published before: nobody knows an earlier list, so publish it with legal_documents.publish"
       )}

  defp recipients(project_id, opts) do
    parties = if opts[:parties] == false, do: [], else: parties(project_id)

    subscribers =
      if opts[:subscribers] == false,
        do: [],
        else:
          Repo.all(
            from(s in Subscriber,
              where: s.project_id == ^project_id and s.status == "confirmed",
              order_by: s.id,
              select: %{subscriber_id: s.id, hash: s.email_hash}
            )
          )

    # the party's mail names its agreement: it wins over a subscription of the same address
    Enum.uniq_by(parties ++ subscribers, & &1.hash)
  end

  defp parties(project_id) do
    for p <-
          Repo.all(
            from(p in Party,
              where: p.project_id == ^project_id and is_nil(p.deleted_at) and p.notices,
              where:
                p.id in subquery(
                  from(d in Document,
                    where:
                      d.project_id == ^project_id and d.type == "dpa" and
                        d.status in ~w(ready out_for_signature signed),
                    select: d.party_id
                  )
                ),
              order_by: p.id
            )
          ),
        {:ok, p} <- [Parties.get(project_id, p.id)],
        to <- addresses(p),
        do: %{party_id: p.id, hash: Tokens.email_hash(project_id, to)}
  end

  @doc "The addresses of a party for notices: its contacts', else its signatory's."
  @spec addresses(Party.t()) :: [String.t()]
  def addresses(p) do
    contacts = for %{"email" => e} <- p.people["contacts"] || [], do: e
    if contacts == [], do: List.wrap(p.people["signatory"]["email"]), else: contacts
  end

  @doc "The address of a party's notices with this `Tokens.email_hash/2` (or its first bytes), or nil."
  @spec address(Party.t(), binary()) :: String.t() | nil
  def address(p, hash),
    do:
      Enum.find(
        addresses(p),
        &String.starts_with?(Tokens.email_hash(p.project_id, &1), hash)
      )

  @doc """
  Publishes the planned version of `d` and queues the mails. `attrs`: `effective_at` (a `Date`), `note`. Call it in a
  write transaction. `{:ok, {document, version}}`.
  """
  @spec send(Document.t(), map(), map(), {String.t(), Ket.Actor.t()}) ::
          {:ok, {Document.t(), DocumentVersion.t()}} | {:error, Error.t()}
  def send(d, plan, attrs, {org_id, actor}) do
    now = DateTime.utc_now()

    notice = %{
      "changes" => Enum.map(plan.changes, &brief/1),
      "effective_at" => Date.to_iso8601(attrs.effective_at),
      "note" => attrs[:note],
      "recipients" => length(plan.recipients),
      "sent_at" => DateTime.to_iso8601(now),
      "by" => actor.id
    }

    with :ok <- if(plan.recipients == [], do: :ok, else: Mail.ready(d.env_id)),
         {:ok, {d, v, _}} <- published(d, attrs, {org_id, actor}),
         {:ok, v} <- v |> Ecto.Changeset.change(notice: notice) |> Repo.update() do
      for r <- plan.recipients, do: Jobs.Mail.enqueue(args(v, r))

      Webhooks.enqueue_org("subprocessors.changed", org_id, actor, %{
        project_id: d.project_id,
        document_id: d.id,
        number: d.number,
        version: v.version,
        url: Publishing.url(d),
        effective_at: notice["effective_at"],
        changes: Enum.map(notice["changes"], &Map.take(&1, ~w(change name)))
      })

      {:ok, {d, v}}
    end
  end

  # a version that is public already is only announced
  defp published(%{status: "published"} = d, _attrs, _who),
    do: with({:ok, v} <- Documents.version(d, nil), do: {:ok, {d, v, []}})

  defp published(d, attrs, who), do: Publishing.publish(d, %{note: attrs[:note]}, who)

  defp args(v, %{subscriber_id: id}), do: %{kind: "notice", version_id: v.id, subscriber_id: id}

  defp args(v, %{party_id: id, hash: hash}),
    do: %{kind: "notice", version_id: v.id, party_id: id, email_hash: Base.encode16(hash)}

  # what a mail, the changelog and the webhook say about one change
  defp brief(c) do
    e = c.after || c.before

    %{
      "change" => c.change,
      "name" => e["name"],
      "purpose" => e["purpose"],
      "location" => e["location"],
      "fields" => fields(c)
    }
  end

  defp fields(%{before: %{} = a, after: %{} = b}),
    do: for(k <- ~w(name purpose data location country mechanism), a[k] != b[k], do: k)

  defp fields(_), do: []

  @doc "The changes of a notice (or of a facts diff) as lines of text."
  @spec lines([map()], map(), String.t() | nil) :: String.t()
  def lines(changes, page, locale) do
    Enum.map_join(changes, "\n", fn c ->
      more = Enum.reject([c["purpose"], c["location"]], &(&1 in [nil, ""]))
      name = if more == [], do: c["name"], else: "#{c["name"]} (#{Enum.join(more, ", ")})"
      "- " <> Copy.text(page, locale, "change_#{c["change"]}", %{"name" => name})
    end)
  end

  @doc "A facts diff in the shape `lines/3` prints."
  @spec briefs([map()]) :: [map()]
  def briefs(changes) do
    for c <- changes do
      e = c.after || c.before

      %{
        "change" => c.change,
        "name" => e["name"] || e["label"] || e["title"] || c.section,
        "purpose" => c.section
      }
    end
  end
end
