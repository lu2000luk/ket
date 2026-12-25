defmodule Ket.DataRequests.Forms do
  @moduledoc """
  Data request forms (`dsr_forms`, 14 §14, §21). Members edit the draft columns; `publish/2` freezes them into
  `published` with the next `version`, which is what the public and every submission see until the next publish.
  `close/2` stops new submissions (the public answers 410) and keeps the ones there are; publishing opens it again.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.DataRequests.{Captcha, Copy, Definition, Form, Mail, Page, Submission}
  alias Ket.{Error, Repo, Tenancy}

  @doc "A page of the environment's forms by name, with each one's submission counts."
  @spec list(String.t(), keyword()) ::
          {:ok, {[{Form.t(), map()}], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts) do
    q = from(f in Form, where: f.env_id == ^env_id and is_nil(f.deleted_at))
    q = Repo.Page.search(q, [:name, :slug], opts[:q])

    with {:ok, {rows, next}} <-
           Repo.Page.query(q, [asc: :name, asc: :id], opts[:limit], opts[:after]) do
      counts = counts(Enum.map(rows, & &1.id))
      {:ok, {Enum.map(rows, &{&1, Map.get(counts, &1.id, %{})}), next}}
    end
  end

  @doc "Submissions of the last 30 days per form and status."
  @spec counts([String.t()]) :: %{String.t() => %{String.t() => non_neg_integer()}}
  def counts(ids) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    from(s in Submission,
      where: s.form_id in ^ids and s.inserted_at > ^since,
      group_by: [s.form_id, s.status],
      select: {s.form_id, s.status, count(s.id)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, status, n} -> {status, n} end)
    |> Map.new(fn {id, l} -> {id, Map.new(l)} end)
  end

  @doc "The form `ref` (`dsf_` id or slug) of the environment."
  @spec get(String.t(), String.t()) :: {:ok, Form.t()} | {:error, Error.t()}
  def get(env_id, ref) do
    q = from(f in Form, where: f.env_id == ^env_id and is_nil(f.deleted_at))

    q =
      case Ket.ID.decode(ref, "dsf") do
        {:ok, _} -> from(f in q, where: f.id == ^ref)
        :error -> from(f in q, where: f.slug == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "data request form not found")}
      f -> {:ok, f}
    end
  end

  @doc "The live form behind a public URL (`/p/v1/dsr/<org>/<project>/<slug>`), its row unfrozen."
  @spec by_path(String.t(), String.t(), String.t()) :: {:ok, Form.t()} | :error
  def by_path(org, project, slug) do
    with %{id: org_id} <- Tenancy.get_org_by_slug(org),
         %{id: project_id} <- Tenancy.get_project_by_slug(org_id, project),
         %Form{published: %{}} = f <-
           Repo.one(
             from(f in Form,
               where: f.project_id == ^project_id and f.slug == ^slug and is_nil(f.deleted_at)
             )
           ),
         %{deleted_at: nil} <- Tenancy.get_environment(f.env_id) do
      {:ok, f}
    else
      _ -> :error
    end
  end

  @doc "The form of a submission, deleted or not, as published."
  @spec of(Submission.t()) :: Form.t()
  def of(%Submission{form_id: id}), do: Form |> Repo.get!(id) |> Definition.published()

  @doc "A new draft in `target` (`org_id`, `project_id`, `env_id`) by actor id `by`; the parts not given get their defaults."
  @spec create(map(), map(), String.t()) :: {:ok, Form.t()} | {:error, term()}
  def create(target, attrs, by) do
    ids = Map.take(target, [:org_id, :project_id, :env_id])
    {parts, head} = split(attrs)
    form = struct(Form, Map.put(ids, :created_by, by))

    form |> Form.changeset(Map.merge(head, Definition.new(parts))) |> save(&Repo.insert/1)
  end

  @doc "Changes the draft: every part given replaces that part whole (missing settings in it get their defaults)."
  @spec update(Form.t(), map()) :: {:ok, Form.t()} | {:error, term()}
  def update(f, attrs), do: f |> changed(attrs) |> save(&Repo.update/1)

  @doc "The form with `attrs` as `update/2` would change it, not saved."
  @spec overlay(Form.t(), map()) :: {:ok, Form.t()} | {:error, term()}
  def overlay(f, attrs),
    do: f |> changed(attrs) |> save(&{:ok, Ecto.Changeset.apply_changes(&1)})

  defp changed(f, attrs) do
    {parts, head} = split(attrs)
    Form.changeset(f, Map.merge(head, Definition.fill(parts)))
  end

  defp split(attrs) do
    # one spelling whatever the Op cast left: JSON maps with string keys
    attrs = attrs |> Jason.encode!() |> Jason.decode!()
    Map.split(attrs, Enum.map(Definition.parts(), &Atom.to_string/1))
  end

  defp save(cs, write) do
    with {:ok, f} <- Ecto.Changeset.apply_action(cs, :save),
         :ok <- Definition.check(f),
         do: write.(cs)
  end

  @doc "Deletes the form (its slug is free again); its submissions stay and go on."
  @spec delete(Form.t()) :: {:ok, Form.t()} | {:error, term()}
  def delete(f), do: f |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()

  @doc "Freezes the draft as the next version and serves it."
  @spec publish(Form.t()) :: {:ok, Form.t()} | {:error, term()}
  def publish(f) do
    case Definition.publish_problems(f) do
      [] ->
        f
        |> Ecto.Changeset.change(
          status: "published",
          version: f.version + 1,
          published: Definition.freeze(f),
          published_at: DateTime.utc_now()
        )
        |> Repo.update()

      problems ->
        {:error,
         Error.new(
           :invalid_input,
           "the form cannot be published: " <> Enum.map_join(problems, "; ", & &1.message),
           %{problems: problems}
         )}
    end
  end

  @doc "Stops new submissions."
  @spec close(Form.t()) :: {:ok, Form.t()} | {:error, term()}
  def close(%Form{status: "draft"}),
    do: {:error, Error.new(:conflict, "a form that was never published has nothing to close")}

  def close(f), do: f |> Ecto.Changeset.change(status: "closed") |> Repo.update()

  @doc "The public address of the form; `.json` after it is the published definition."
  @spec url(Form.t()) :: String.t()
  def url(f) do
    org = Tenancy.get_org(f.org_id)
    project = Tenancy.get_project(f.project_id)
    "#{Mail.base()}/p/v1/dsr/#{org && org.slug}/#{project && project.slug}/#{f.slug}"
  end

  @doc """
  The draft in `opts.locale` (default its first): the public definition, the emails with sample values, what is missing,
  and `html`, the page `opts.page` (`form`, `sent`, `code`, `verify`, `status`, `needs_info`, `download`, `closed`) in
  `opts.scheme` with sample values, complete in itself for a frame's `srcdoc`.
  """
  @spec preview(Form.t(), map()) :: map()
  def preview(f, opts) do
    locale = Definition.locale(f, List.wrap(opts[:locale]))
    type = Enum.find_value(f.request_types, "access", &(&1["enabled"] && &1["type"]))
    project = Tenancy.get_project(f.project_id)

    vars = %{
      "app" => (project && project.name) || f.name,
      "type" => type,
      "request" => Definition.label(f, type, locale),
      "deadline" => Date.utc_today() |> Date.add(30) |> Date.to_iso8601(),
      "message" => "…",
      "reason" => "…",
      "valid" => "24 hours",
      "status_url" => Mail.url("status", "…"),
      "download_url" => Mail.url("download", "…")
    }

    emails =
      for kind <- Enum.sort(Copy.email_kinds()) do
        m = Mail.render(f, %{locale: locale}, kind, Map.merge(vars, sample(f, type, kind)))
        tpl = Definition.email(f, kind, locale)
        %{kind: kind, subject: m.subject, text: m.text, template: Map.take(tpl, ~w(subject body))}
      end

    view = page(opts[:page] || "form", f, locale, type)

    %{
      html:
        f
        |> Page.document(locale, view, scheme: opts[:scheme], base: Mail.base())
        |> IO.iodata_to_binary(),
      definition: Definition.public(f, locale),
      emails: emails,
      missing: Map.get(Definition.missing(f), locale, []),
      problems: Definition.publish_problems(f)
    }
  end

  defp page("sent", _f, _l, _t), do: {:sent, %{submission: ""}}
  defp page("code", _f, _l, _t), do: {:code, %{submission: ""}}
  defp page("verify", _f, _l, type), do: {:verify, %{type: type}}
  defp page("download", _f, _l, _t), do: {:download, %{}}
  defp page("closed", _f, _l, _t), do: {:message, "closed_md"}

  defp page(kind, f, locale, type) when kind in ~w(status needs_info) do
    state = if kind == "status", do: "in_review", else: "needs_info"
    now = DateTime.utc_now()

    public = %{
      type_label: Definition.label(f, type, locale),
      state: state,
      state_label: Definition.strings(f, locale)["state." <> state],
      submitted_at: now,
      deadline_at: DateTime.add(now, 30, :day),
      reason: nil,
      message: if(kind == "needs_info", do: "…"),
      can_download: false
    }

    {:status, public, %{token: ""}}
  end

  defp page(_form, f, _locale, _type) do
    c = Captcha.public(f)
    shown = if c && c.mode == "always", do: c

    # a preview runs no script: the place of the captcha, not its server
    {:form, %{captcha: shown && %{shown | script: ""}}}
  end

  defp sample(f, type, "verify") do
    if Definition.email_mode(f, type) == "code",
      do: %{"code" => "123456"},
      else: %{"verify_url" => Mail.url("verify", "…")}
  end

  defp sample(_f, _type, "export_code"), do: %{"code" => "123456"}
  defp sample(_f, _type, _kind), do: %{}

  @doc "A draft copy named `name` at `slug`."
  @spec duplicate(Form.t(), String.t(), String.t(), String.t()) ::
          {:ok, Form.t()} | {:error, term()}
  def duplicate(f, slug, name, by) do
    parts = Map.take(f, Definition.parts())
    create(f, Map.merge(parts, %{slug: slug, name: name}), by)
  end
end
