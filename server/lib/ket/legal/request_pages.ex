defmodule Ket.Legal.RequestPages do
  @moduledoc """
  Request pages (22 §16): drafts, publishing, the public address and its code. A new version changes what the next
  visitor gets; requests that were sent go on with the page as it is published then.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.DataRequests.Captcha
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Legal.{Facts, Mail, Page, Request, RequestCopy, RequestForm, RequestHtml, RequestPage}
  alias Ket.Messaging.Links

  @doc "A page of request pages by name, each with its number of requests per status."
  @spec list(String.t(), keyword()) ::
          {:ok, {[{RequestPage.t(), map()}], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, opts) do
    q = from(p in RequestPage, where: p.project_id == ^project_id and is_nil(p.deleted_at))
    q = Repo.Page.search(q, [:name, :slug], opts[:q])

    with {:ok, {rows, next}} <-
           Repo.Page.query(q, [asc: :name, asc: :id], opts[:limit], opts[:after]) do
      counts = counts(Enum.map(rows, & &1.id))
      {:ok, {Enum.map(rows, &{&1, counts[&1.id] || %{}}), next}}
    end
  end

  @doc "Requests by page and status."
  def counts(ids) do
    from(r in Request,
      where: r.page_id in ^ids,
      group_by: [r.page_id, r.status],
      select: {r.page_id, r.status, count(r.id)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, status, n} -> {status, n} end)
    |> Map.new(fn {id, l} -> {id, Map.new(l)} end)
  end

  @doc "The page `ref` (`lrp_` id or slug) of the project."
  @spec get(String.t(), String.t()) :: {:ok, RequestPage.t()} | {:error, Error.t()}
  def get(project_id, ref) do
    q = from(p in RequestPage, where: p.project_id == ^project_id and is_nil(p.deleted_at))

    q =
      if Ket.ID.decode(ref, "lrp") != :error,
        do: from(p in q, where: p.id == ^ref),
        else: from(p in q, where: p.slug == ^ref)

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no request page #{inspect(ref)} in the project")}
      p -> {:ok, p}
    end
  end

  @doc "The page behind a public address, when it was ever published."
  @spec by_path(String.t(), String.t(), String.t()) :: {:ok, RequestPage.t()} | :error
  def by_path(org, project, slug) do
    with %{id: org_id} <- Tenancy.get_org_by_slug(org),
         %{id: project_id} <- Tenancy.get_project_by_slug(org_id, project),
         {:ok, %{published: %{}} = p} <- get(project_id, slug),
         true <- p.slug == slug do
      {:ok, p}
    else
      _ -> :error
    end
  end

  @doc "The page of a request, deleted or not."
  @spec of(Request.t()) :: RequestPage.t() | nil
  def of(%{page_id: id}), do: id && Repo.get(RequestPage, id)

  @doc "A new draft; `attrs` hold `name`, `slug`, `env_id` and parts of `Ket.Legal.RequestForm`."
  @spec create(String.t(), map(), String.t() | nil) :: {:ok, RequestPage.t()} | {:error, term()}
  def create(project_id, attrs, by) do
    {parts, head} = split(attrs)

    with {:ok, env} <- Facts.env(project_id, head["env_id"]) do
      head = Map.merge(head, %{"draft" => RequestForm.new(parts), "env_id" => env.id})

      %RequestPage{project_id: project_id, created_by: by}
      |> RequestPage.changeset(head)
      |> save(&Repo.insert/1)
    end
  end

  @doc "Changes the draft; a part given replaces that part whole, with its defaults."
  @spec update(RequestPage.t(), map()) :: {:ok, RequestPage.t()} | {:error, term()}
  def update(p, attrs), do: changed(p, attrs, &Repo.update/1)

  @doc "The page with `attrs` as `update/2` would change it, not saved."
  @spec overlay(RequestPage.t(), map()) :: {:ok, RequestPage.t()} | {:error, term()}
  def overlay(p, attrs), do: changed(p, attrs, &{:ok, Ecto.Changeset.apply_changes(&1)})

  defp changed(p, attrs, write) do
    {parts, head} = split(attrs)

    with {:ok, env} <- Facts.env(p.project_id, head["env_id"] || p.env_id) do
      draft = Map.merge(p.draft, RequestForm.fill(parts))

      p
      |> RequestPage.changeset(Map.merge(head, %{"draft" => draft, "env_id" => env.id}))
      |> save(write)
    end
  end

  # one spelling whatever the Op cast left: JSON maps with string keys
  defp split(attrs) do
    attrs
    |> Jason.encode!()
    |> Jason.decode!()
    |> Map.split(Enum.map(RequestForm.parts(), &Atom.to_string/1))
  end

  defp save(cs, write) do
    with {:ok, p} <- Ecto.Changeset.apply_action(cs, :save),
         :ok <- RequestForm.check(p.draft),
         do: write.(cs)
  end

  @doc "Freezes the draft as the next version and serves it; opens a closed page again."
  @spec publish(RequestPage.t()) :: {:ok, RequestPage.t()} | {:error, term()}
  def publish(p) do
    case RequestForm.publish_problems(p) do
      [] ->
        p
        |> Ecto.Changeset.change(
          status: "published",
          version: p.version + 1,
          published: p.draft,
          published_at: DateTime.utc_now()
        )
        |> Repo.update()

      problems ->
        {:error,
         Error.new(
           :invalid_input,
           "the page cannot be published: " <> Enum.map_join(problems, "; ", & &1.message),
           %{problems: problems}
         )}
    end
  end

  @doc "Takes no new requests."
  @spec close(RequestPage.t()) :: {:ok, RequestPage.t()} | {:error, term()}
  def close(%{status: "draft"}),
    do: {:error, Error.new(:conflict, "the page was never published, there is nothing to close")}

  def close(p), do: p |> Ecto.Changeset.change(status: "closed") |> Repo.update()

  @doc "Deletes the page (its slug is free again); its requests stay."
  @spec delete(RequestPage.t()) :: {:ok, RequestPage.t()} | {:error, term()}
  def delete(p),
    do:
      p
      |> Ecto.Changeset.change(status: "closed", deleted_at: DateTime.utc_now())
      |> Repo.update()

  @doc "The path below the install of the page."
  @spec path(RequestPage.t()) :: String.t()
  def path(p) do
    project = Tenancy.get_project(p.project_id)
    org = project && Tenancy.get_org(project.org_id)
    "/p/v1/legal/#{org && org.slug}/#{project && project.slug}/request/#{p.slug}"
  end

  @spec url(RequestPage.t()) :: String.t()
  def url(p), do: Links.base() <> path(p)

  @doc "Copy-paste code for the page's address."
  @spec snippets(String.t()) :: [map()]
  def snippets(url) do
    src = Plug.HTML.html_escape(url)

    [
      %{
        kind: "link",
        title: "Link",
        language: "html",
        content: ~s(<a href="#{src}">Request a data processing agreement</a>)
      },
      %{
        kind: "iframe",
        title: "Frame",
        language: "html",
        content:
          ~s(<iframe src="#{src}" title="Request a data processing agreement" ) <>
            ~s(style="width:100%;height:1100px;border:0"></iframe>)
      }
    ]
  end

  @doc """
  The draft as the public would see it: `html` of `opts.page` (`RequestHtml.previews/0`) for `opts.document` in
  `opts.locale` with sample values, the texts a locale lacks, and what stops it from being published.
  """
  @spec preview(RequestPage.t(), map()) :: map()
  def preview(p, opts) do
    f = p.draft
    locale = locale(f, List.wrap(opts[:locale]))
    offers = offers(p, f)

    o =
      Enum.find(offers, List.first(offers), &(opts[:document] in [&1.key, &1.doc["template"]]))

    theme = if opts[:scheme], do: Map.put(f["theme"], "scheme", opts[:scheme]), else: f["theme"]

    view = %{
      form: %{f | "theme" => theme},
      locale: locale,
      company: Mail.company(p.project_id),
      nonce: "",
      base: Links.base(),
      langs: []
    }

    html =
      if o,
        do: RequestHtml.sample(opts[:page] || "form", view, p, offers, o),
        else:
          Page.message("not_found", %{}, %{page: %{"theme" => theme}, locale: "en", nonce: ""})

    %{
      html: IO.iodata_to_binary(html),
      locale: locale,
      missing: if(locale == "en", do: [], else: RequestCopy.missing(f["content"], locale)),
      strings: RequestCopy.fallbacks(f["content"], locale),
      problems: RequestForm.publish_problems(p)
    }
  end

  @doc "The documents of the definition `f` that can be offered now, in order."
  @spec offers(RequestPage.t(), map()) :: [map()]
  def offers(p, f) do
    for doc <- f["documents"], {:ok, o} <- [RequestForm.offer(p, doc)], do: o
  end

  @doc "The locale a visitor gets: an exact match of a wanted one, then its language, then the first."
  @spec locale(map(), [String.t()]) :: String.t()
  def locale(%{"locales" => [default | _] = locales}, wanted) do
    language = &(&1 |> String.split("-") |> hd() |> String.downcase())

    # a query may hold anything (`?lang[a]=b`)
    wanted
    |> Enum.filter(&is_binary/1)
    |> Enum.find_value(default, fn w ->
      Enum.find(locales, &(String.downcase(&1) == String.downcase(w))) ||
        Enum.find(locales, &(language.(&1) == language.(w)))
    end)
  end

  @doc "What a page shows of its captcha, nil without one."
  def captcha(p), do: p |> RequestForm.guard() |> Captcha.public()
end
