defmodule Ket.Legal.Publishing do
  @moduledoc """
  Public documents (22 §13.4): `publish/3` puts a document's current version at
  `/p/v1/legal/<org>/<project>/<slug>`, `unpublish/1` takes the address down, `void/2` ends a document that is not
  public. Every version that was ever published stays readable under `/v/<n>` while the document is public.

  Documents with one slug are the languages of one page. A published privacy or cookie policy can set the link of the
  cookie banner and its `policy_version`, which asks every visitor again (06 §5.3.5).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{Banner, Consent}
  alias Ket.{Error, Repo, Tenancy, Webhooks}
  alias Ket.Legal.{Document, Documents, DocumentVersion, Facts, Render}
  alias Ket.Messaging.Links

  @slugs %{
    "privacy_policy" => "privacy",
    "cookie_policy" => "cookies",
    "terms" => "terms",
    "subprocessors" => "subprocessors",
    "ropa" => "ropa"
  }
  @slug ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
  @links %{"privacy_policy" => "privacy_policy", "cookie_policy" => "cookie_policy"}

  @doc """
  Publishes the current version of `d`: `{:ok, {document, version, envs}}`, `envs` the ids of the environments whose
  banner changed. `attrs`: `slug`, `note` (the changelog line), `reprompt` (ask visitors for consent again), `banner_link`
  (set the banner's policy link), `env_ids` (environments of the banner, default the document's). Call it in a write
  transaction; `legal_document.published` fires with it.
  """
  @spec publish(Document.t(), map(), {String.t(), Ket.Actor.t()}) ::
          {:ok, {Document.t(), DocumentVersion.t(), [String.t()]}} | {:error, Error.t()}
  def publish(d, attrs, {org_id, actor}) do
    now = DateTime.utc_now()

    with :ok <- publishable(d),
         {:ok, slug} <- slug(d, attrs[:slug]),
         {:ok, v} <- Documents.version(d, nil),
         {:ok, d} <-
           set(d,
             slug: slug,
             status: "published",
             published_version: v.version,
             published_at: now,
             facts_notified: nil
           ),
         {:ok, v} <-
           v
           |> Ecto.Changeset.change(
             published_at: v.published_at || now,
             public_markdown: v.body["markdown"],
             note: attrs[:note] || v.note
           )
           |> Repo.update(),
         {:ok, envs} <- banner(d, attrs) do
      object = d |> Ket.Legal.event() |> Map.merge(%{version: v.version, url: url(d)})
      Webhooks.enqueue_org("legal_document.published", org_id, actor, object)
      {:ok, {d, v, envs}}
    end
  end

  defp publishable(%{audience: "customer"} = d),
    do:
      no(
        d,
        "is an agreement with a customer: only policies and records without a party are published"
      )

  defp publishable(%{status: s}) when s in ~w(ready published), do: :ok

  defp publishable(%{status: "draft"} = d),
    do:
      no(
        d,
        "changed since its last render: call legal_documents.render, check the text, then publish"
      )

  defp publishable(d), do: no(d, "is #{d.status} and cannot be published: issue a new document")

  defp no(d, what), do: {:error, Error.new(:conflict, "#{d.number} #{what}")}

  defp slug(d, asked) do
    slug = asked || d.slug || @slugs[d.type] || d.number |> String.downcase()

    cond do
      not (slug =~ @slug) or byte_size(slug) > 80 ->
        {:error,
         Error.new(
           :invalid_input,
           "slug #{inspect(slug)} has 1..80 lower-case letters, digits and single dashes, such as privacy"
         )}

      other = taken(d, slug) ->
        {:error,
         Error.new(
           :conflict,
           "#{other} is public at /#{slug} in #{d.locale}: pass another slug, or take that one down first"
         )}

      true ->
        {:ok, slug}
    end
  end

  # the unique index refuses two publishes at the same moment
  defp taken(d, slug) do
    Repo.one(
      from(x in Document,
        where: x.project_id == ^d.project_id and x.slug == ^slug and x.locale == ^d.locale,
        where: not is_nil(x.published_version) and x.id != ^d.id,
        select: x.number
      )
    )
  end

  # compare-and-set: a render or an edit meanwhile is a conflict
  defp set(d, fields) do
    fields = Keyword.put(fields, :updated_at, DateTime.utc_now())

    case Repo.update_all(
           from(x in Document, where: x.id == ^d.id and x.updated_at == ^d.updated_at),
           set: fields
         ) do
      {1, _} -> {:ok, struct!(d, fields)}
      _ -> no(d, "changed at the same moment: read it again, then repeat")
    end
  end

  @doc "Takes the address of a published document down; its versions stay."
  @spec unpublish(Document.t()) :: {:ok, Document.t()} | {:error, Error.t()}
  def unpublish(%{published_version: nil} = d), do: no(d, "is not published")

  def unpublish(d) do
    status = if d.status == "published", do: "ready", else: d.status
    set(d, status: status, published_version: nil, published_at: nil, facts_notified: nil)
  end

  @doc "Marks a document void with the reason; its text and PDF stay readable for members."
  @spec void(Document.t(), String.t()) :: {:ok, Document.t()} | {:error, Error.t()}
  def void(%{published_version: n} = d, _reason) when n != nil,
    do: no(d, "is public: take it down with legal_documents.unpublish first")

  # voiding the envelope ends its signing links first
  def void(%{status: "out_for_signature"} = d, _),
    do: no(d, "is out for signature: void its envelope first with legal_envelopes.void")

  def void(%{status: s} = d, _) when s in ~w(void archived), do: no(d, "is already #{s}")

  def void(d, reason),
    do: set(d, status: "void", voided_at: DateTime.utc_now(), void_reason: reason)

  # --- the consent banner -------------------------------------------------------------------------------------------

  defp banner(d, attrs) do
    case {@links[d.type], attrs[:reprompt], attrs[:banner_link]} do
      {nil, true, _} ->
        {:error,
         Error.new(
           :invalid_input,
           "only a privacy or cookie policy can ask visitors for consent again: leave reprompt out"
         )}

      {link, reprompt, set} when link != nil and (reprompt == true or set == true) ->
        put_banners(d.project_id, attrs[:env_ids] || [d.env_id], banner_change(d, link, attrs))

      _ ->
        {:ok, []}
    end
  end

  defp put_banners(project_id, ids, change) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, done} ->
      case put_banner(project_id, id, change) do
        {:ok, false} -> {:cont, {:ok, done}}
        {:ok, env_id} -> {:cont, {:ok, done ++ [env_id]}}
        e -> {:halt, e}
      end
    end)
  end

  defp banner_change(d, link, attrs) do
    link = if attrs[:banner_link] && Links.base() != "", do: %{link => url(d)}, else: %{}

    version =
      if attrs[:reprompt],
        do: %{"policy_version" => "#{d.slug}-v#{d.published_version}"},
        else: %{}

    {link, version}
  end

  # `settings` is rewritten whole: read it again under the lock
  defp put_banner(project_id, ref, {link, version}) do
    with {:ok, env} <- Facts.env(project_id, ref),
         env = Tenancy.lock_environment(env),
         consent = Consent.stored(env.settings),
         old = consent["banner"] || %{},
         new = old |> Map.put("links", Map.merge(old["links"] || %{}, link)) |> Map.merge(version),
         {:changed, true} <- {:changed, new != Map.put(old, "links", old["links"] || %{})},
         {:ok, new} <- Banner.validate(new),
         settings = Map.put(env.settings || %{}, "consent", Map.put(consent, "banner", new)),
         {:ok, env} <- Tenancy.update_environment(env, %{settings: settings}) do
      Consent.changed(env.id)
      {:ok, env.id}
    else
      {:changed, false} -> {:ok, false}
      e -> e
    end
  end

  # --- addresses ----------------------------------------------------------------------------------------------------

  @doc "The public address of `d`; `/v/<n>` and the endings `.md`, `.json`, `.pdf` follow it."
  @spec url(Document.t()) :: String.t()
  def url(d), do: Links.base() <> path(d)

  @doc "`url/1` without the host."
  @spec path(Document.t()) :: String.t()
  def path(d) do
    project = Tenancy.get_project(d.project_id)
    org = Tenancy.get_org(project.org_id)
    "/p/v1/legal/#{org.slug}/#{project.slug}/#{d.slug}"
  end

  @doc "The published documents of a project at `slug`, one per language, the project's default language first."
  @spec at(String.t(), String.t()) :: [Document.t()]
  def at(project_id, slug) do
    default = Documents.settings(project_id).default_locale

    from(d in Document,
      where: d.project_id == ^project_id and d.slug == ^slug and not is_nil(d.published_version)
    )
    |> Repo.all()
    |> Enum.sort_by(&{&1.locale != default, &1.locale})
  end

  @doc "The versions of `d` that were ever published, newest first."
  @spec versions(Document.t()) :: [DocumentVersion.t()]
  def versions(d) do
    Repo.all(
      from(v in DocumentVersion,
        where: v.document_id == ^d.id and not is_nil(v.published_at),
        order_by: [desc: v.version]
      )
    )
  end

  # --- staleness ----------------------------------------------------------------------------------------------------

  @doc """
  What changed in the install since the published version of `d` was rendered, in the parts its text prints; `[]` for a
  document that is not published. `now` is `facts/3` of its project.
  """
  @spec stale(Document.t(), map()) :: [map()]
  def stale(%{published_version: nil}, _now), do: []

  def stale(d, now) do
    with %DocumentVersion{facts: %{} = facts} = v <-
           Repo.get_by(DocumentVersion, document_id: d.id, version: d.published_version),
         %{"locales" => locales} <- Documents.content(d, v.template_version),
         %{"body" => body} <- locales[v.locale],
         %{} = today <- now[d.env_id] do
      used = Render.sections(body)
      Enum.filter(Facts.diff(facts, today), &(&1.section in used))
    else
      _ -> []
    end
  end

  @doc "The facts of today per environment of the published documents among `documents`."
  @spec facts(String.t(), String.t(), [Document.t()]) :: %{(String.t() | nil) => map()}
  def facts(org_id, project_id, documents) do
    for id <-
          documents |> Enum.filter(& &1.published_version) |> Enum.map(& &1.env_id) |> Enum.uniq(),
        {:ok, env} <- [Facts.env(project_id, id)],
        into: %{},
        do: {id, Facts.snapshot(org_id, env)}
  end
end
