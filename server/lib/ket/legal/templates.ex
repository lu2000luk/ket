defmodule Ket.Legal.Templates do
  @moduledoc """
  Legal templates and their versions (22 §12.1). A stored template is edited as a draft (`update/2`), `publish/3`
  makes the next immutable version. Built-in and repo templates are read-only here: their versions come from
  `Ket.Legal.Builtin` and `Ket.Legal.RepoSource` through `put_item/5`; `duplicate/4` copies one into a stored
  template to edit.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Builtin, Render, RepoSource, Source, Template, TemplateVersion}
  alias Ket.Repo.Page

  @content ~w(default_locale locales vars_schema filled_by)

  @doc "The size limit of one template body, KiB (`KET_LEGAL_TEMPLATE_MAX_KB`)."
  def max_kb, do: Application.get_env(:ket, :boot, [])[:legal_template_max_kb] || 256

  @doc "A page of the project's templates by name; filters `type`, `source`, `audience`, text `q`."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Template.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    :ok = Builtin.ensure(project_id)

    from(t in Template, where: t.project_id == ^project_id and is_nil(t.deleted_at))
    |> filter(:type, f[:type])
    |> filter(:source, f[:source])
    |> filter(:audience, f[:audience])
    |> Page.search([:name, :key], page[:q])
    |> Page.query([asc: :name, asc: :id], page[:limit], page[:after])
  end

  defp filter(q, _field, nil), do: q
  defp filter(q, field, v), do: where(q, [t], field(t, ^field) == ^v)

  @doc "A template by `lgt_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, Template.t()} | {:error, Error.t()}
  def get(project_id, ref) do
    :ok = Builtin.ensure(project_id)

    q = from(t in Template, where: t.project_id == ^project_id and is_nil(t.deleted_at))

    q =
      if String.starts_with?(ref, "lgt_") and Ket.ID.decode(ref, "lgt") != :error,
        do: where(q, [t], t.id == ^ref),
        else: where(q, [t], t.key == ^ref)

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no legal template #{inspect(ref)} in the project")}
      t -> {:ok, t}
    end
  end

  @doc "Version `n` of `t`."
  @spec version(Template.t(), integer()) :: {:ok, TemplateVersion.t()} | {:error, Error.t()}
  def version(%{id: id} = t, n) do
    case Repo.get_by(TemplateVersion, template_id: id, version: n) do
      nil -> {:error, Error.new(:not_found, "#{t.key} has no version #{n}")}
      v -> {:ok, v}
    end
  end

  @doc "A page of versions, newest first."
  def versions(%{id: id}, page) do
    from(v in TemplateVersion, where: v.template_id == ^id)
    |> Page.query([desc: :version], page[:limit], page[:after])
  end

  @doc "The version new documents in `env` use: the published one, or for a repo template the one `env` has deployed."
  @spec current(Template.t(), struct()) :: {:ok, TemplateVersion.t()} | {:error, Error.t()}
  def current(%{source: "repo"} = t, env), do: RepoSource.version(t, env)

  def current(%{version: 0} = t, _env),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{t.key} was never published: publish it with legal_templates.publish first"
       )}

  def current(t, _env), do: version(t, t.version)

  @doc "Creates a stored template with `content` as its draft."
  @spec create(String.t(), map(), String.t() | nil) ::
          {:ok, Template.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(project_id, attrs, by) do
    type = attrs[:type] || "custom"
    audience = attrs[:audience] || Template.default_audience(type)
    content = content(attrs[:content])

    with :ok <- free_key(attrs.key),
         :ok <- Render.check(content, type, audience) do
      %Template{project_id: project_id}
      |> Template.changeset(%{
        key: attrs.key,
        name: attrs[:name] || attrs.key,
        type: type,
        audience: audience,
        source: "stored",
        draft: content,
        draft_note: attrs[:note],
        created_by: by
      })
      |> Repo.insert()
    end
  end

  defp free_key(key) do
    if String.starts_with?(key, Builtin.prefix()),
      do:
        {:error,
         Error.new(
           :invalid_input,
           "keys starting with #{Builtin.prefix()} belong to the built-in templates"
         )},
      else: :ok
  end

  defp content(c) when is_map(c) do
    Map.merge(%{"vars_schema" => %{}, "filled_by" => %{}}, Map.take(c, @content))
  end

  defp content(_), do: %{}

  @doc """
  Changes the name or the draft of a stored template; `content` keys are merged over the draft (or last version).
  `note` says what changed in the draft: `publish/3` uses it when it gets none.
  """
  @spec update(Template.t(), map()) ::
          {:ok, Template.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(t, attrs) do
    type = attrs[:type] || t.type
    audience = attrs[:audience] || t.audience

    with :ok <- editable(t),
         {:ok, base} <- draft(t),
         content =
           if(attrs[:content], do: Map.merge(base, content_patch(attrs.content)), else: base),
         :ok <- Render.check(content, type, audience) do
      draft = if t.version == 0 or content != published(t), do: content

      t
      |> Template.changeset(%{
        name: attrs[:name] || t.name,
        type: type,
        audience: audience,
        draft_note: if(draft, do: attrs[:note] || t.draft_note)
      })
      |> Ecto.Changeset.change(draft: draft)
      |> Repo.update()
    end
  end

  @doc "Lets scripts send documents of `t` for signature, or stops them; nil changes nothing. Any source."
  @spec script_send(Template.t(), boolean() | nil) ::
          {:ok, Template.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def script_send(t, nil), do: {:ok, t}
  def script_send(t, on?), do: t |> Ecto.Changeset.change(script_send: on?) |> Repo.update()

  defp content_patch(c), do: Map.take(c, @content)

  defp published(t) do
    case version(t, t.version) do
      {:ok, v} -> v.content
      _ -> nil
    end
  end

  @doc "What an editor shows: the draft, else the last version's content."
  @spec draft(Template.t()) :: {:ok, map()} | {:error, Error.t()}
  def draft(%{draft: %{} = d}), do: {:ok, d}
  def draft(t), do: with({:ok, v} <- version(t, t.version), do: {:ok, v.content})

  defp editable(%{source: "stored"}), do: :ok

  defp editable(%{source: "builtin"} = t),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{t.key} is built in and read-only: copy it with legal_templates.duplicate"
       )}

  defp editable(t),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{t.key} lives in the repository: change legal/#{t.key}.md and deploy, or copy it with legal_templates.duplicate"
       )}

  @doc "Publishes the draft as the next version."
  @spec publish(Template.t(), String.t() | nil, String.t() | nil) ::
          {:ok, {Template.t(), TemplateVersion.t()}} | {:error, Error.t()}
  def publish(t, note, by) do
    with :ok <- editable(t),
         %{} = content <-
           t.draft || {:error, Error.new(:conflict, "#{t.key} has no unpublished changes")},
         :ok <- Render.check(content, t.type, t.audience) do
      v =
        insert_version!(t, content, Source.digest(content), %{
          note: note || t.draft_note,
          created_by: by
        })

      {:ok,
       {t
        |> Ecto.Changeset.change(draft: nil, draft_note: nil, version: v.version)
        |> Repo.update!(), v}}
    end
  end

  @doc "A stored copy of any template (`content` of its draft or last version) as an unpublished draft."
  @spec duplicate(Template.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, Template.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def duplicate(t, key, name, by) do
    with {:ok, content} <- draft(t) do
      create(
        t.project_id,
        %{
          key: key,
          name: name || t.name <> " (copy)",
          type: t.type,
          audience: t.audience,
          content: content
        },
        by
      )
    end
  end

  @doc "Deletes a stored template, or a repo one whose file is deployed nowhere; documents keep their version."
  @spec delete(Template.t()) :: {:ok, Template.t()} | {:error, Error.t()}
  def delete(%{source: "builtin"} = t),
    do: {:error, Error.new(:conflict, "#{t.key} is built in and cannot be deleted")}

  def delete(%{source: "repo"} = t) do
    case RepoSource.envs(t) do
      [] ->
        soft_delete(t)

      envs ->
        {:error,
         Error.new(
           :conflict,
           "legal/#{t.key}.md is still deployed to #{Enum.join(envs, ", ")}: remove the file and deploy first"
         )}
    end
  end

  def delete(t), do: soft_delete(t)

  defp soft_delete(t),
    do: t |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()

  @doc """
  The row and version of a file template (`Ket.Legal.Source` item) of a project, made when missing: a version is
  found by its digest, so a rollback uses the old one again. `lead?: false` leaves the name, type, audience and current
  version of an existing row alone: another environment's file decides what the lists show. Call it in a write
  transaction.
  """
  @spec put_item(String.t(), String.t(), Source.item(), String.t() | nil, keyword()) ::
          {Template.t(), TemplateVersion.t()}
  def put_item(project_id, source, item, commit, opts \\ []) do
    attrs = Map.take(item, [:key, :name, :type, :audience]) |> Map.put(:source, source)

    # two nodes may install the same row at once: the partial unique index decides, the loser reads the winner's
    %Template{project_id: project_id}
    |> Template.changeset(attrs)
    |> Repo.insert!(on_conflict: :nothing)

    t =
      Repo.one!(
        from(t in Template,
          where: t.project_id == ^project_id and t.key == ^item.key and is_nil(t.deleted_at)
        )
      )

    v =
      Repo.one(
        from(v in TemplateVersion,
          where: v.template_id == ^t.id and v.digest == ^item.digest,
          order_by: [desc: v.version],
          limit: 1
        )
      ) || insert_version!(t, item.content, item.digest, %{commit: commit})

    if t.version == 0 or Keyword.get(opts, :lead?, true) do
      {t
       |> Template.changeset(attrs)
       |> Ecto.Changeset.change(version: v.version)
       |> Repo.update!(), v}
    else
      {t, v}
    end
  end

  defp insert_version!(t, content, digest, attrs) do
    last =
      Repo.one(from(v in TemplateVersion, where: v.template_id == ^t.id, select: max(v.version)))

    %TemplateVersion{
      template_id: t.id,
      version: (last || 0) + 1,
      content: content,
      digest: digest,
      inserted_at: DateTime.utc_now()
    }
    |> Ecto.Changeset.change(attrs)
    |> Repo.insert!()
  end
end
