defmodule Ket.Legal.Documents do
  @moduledoc """
  Legal documents and their versions (22 §12, §14.5). `build/3` does the slow part outside the write transaction:
  fill the pinned template version, lay out the PDF, seal and upload it (`store/3`); `add_version/3` commits it: the
  immutable `legal_document_versions` row, the document `ready`. A document changed in between is a conflict, never a
  version that does not match its data.

  PDFs are at `<org>/<project>/legal/<lgd>/<ldv>/document.pdf`, encrypted with a key of their version
  (`Ket.Legal.Sealed`); `file/1` reads one by its object key for presigned downloads.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo, Storage}
  alias Ket.Legal.{Document, DocumentVersion, Facts, Parties, Render, Sealed, Settings, Templates}
  alias Ket.Messaging.Templates.Filters
  alias Ket.Repo.Page

  @prefix %{
    "dpa" => "DPA",
    "baa" => "BAA",
    "subprocessors" => "SUB",
    "ropa" => "ROPA",
    "privacy_policy" => "PRIV",
    "cookie_policy" => "COOK",
    "terms" => "TERMS",
    "custom" => "DOC"
  }

  # --- reads --------------------------------------------------------------------------------------------------------

  @doc """
  A page of documents, newest first. Filters: `type`, `status`, `audience`, `party_id`, `template_id`, `tag`; archived
  ones only with `status: "archived"`; `q` searches number and title.
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Document.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    q = from(d in Document, where: d.project_id == ^project_id)
    q = if f[:status], do: q, else: where(q, [d], d.status != "archived")

    ~w(type status audience party_id template_id)a
    |> Enum.reduce(q, fn k, q ->
      if f[k], do: where(q, [d], field(d, ^k) == ^f[k]), else: q
    end)
    |> by_tag(f[:tag])
    |> Page.search([:number, :title], page[:q])
    |> Page.query([desc: :inserted_at, desc: :id], page[:limit], page[:after])
  end

  # tags hold no quotes, so the quoted text of the JSON array matches whole tags on both dialects
  defp by_tag(q, nil), do: q

  defp by_tag(q, tag) do
    pattern = "%" <> (tag |> Jason.encode!() |> String.replace(~r/[\\%_]/, "\\\\\\0")) <> "%"
    where(q, [d], fragment("CAST(? AS TEXT) LIKE ? ESCAPE '\\'", d.tags, ^pattern))
  end

  @doc "The document by `lgd_` id or number."
  @spec get(String.t(), String.t()) :: {:ok, Document.t()} | {:error, Error.t()}
  def get(project_id, ref) do
    q = from(d in Document, where: d.project_id == ^project_id)

    q =
      if Ket.ID.decode(ref, "lgd") != :error,
        do: where(q, [d], d.id == ^ref),
        else: where(q, [d], d.number == ^ref)

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no legal document #{inspect(ref)} in the project")}
      d -> {:ok, d}
    end
  end

  @doc "Version `n` (nil: the current one) with its `body` opened."
  @spec version(Document.t(), integer() | nil) :: {:ok, DocumentVersion.t()} | {:error, Error.t()}
  def version(%{current_version: 0} = d, nil),
    do:
      {:error,
       Error.new(:conflict, "#{d.number} was never rendered: call legal_documents.render first")}

  def version(d, n) do
    n = n || d.current_version

    case Repo.get_by(DocumentVersion, document_id: d.id, version: n) do
      nil -> {:error, Error.new(:not_found, "#{d.number} has no version #{n}")}
      v -> with {:ok, body} <- Sealed.open(v), do: {:ok, %{v | body: body}}
    end
  end

  @doc "A page of versions, newest first (without their text)."
  def versions(d, page) do
    from(v in DocumentVersion, where: v.document_id == ^d.id)
    |> Page.query([desc: :version, desc: :id], page[:limit], page[:after])
  end

  @doc "The text of an opened version; `mask` hides the counterparty's people."
  @spec markdown(DocumentVersion.t(), boolean()) :: String.t() | nil
  def markdown(%{body: %{"markdown" => md}} = v, true) when is_binary(md) do
    (v.body["names"] || [])
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.reduce(md, &String.replace(&2, Filters.escape(:markdown, &1), "•••"))
  end

  def markdown(%{body: body}, _mask), do: body["markdown"]

  @doc "Whether a version can show people of the counterparty: their names are in it, or nobody can tell (an upload)."
  @spec personal?(DocumentVersion.t()) :: boolean()
  def personal?(v), do: v.source == "uploaded" or (v.body["names"] || []) != []

  @doc "The PDF of an opened version."
  @spec pdf(DocumentVersion.t()) :: {:ok, binary()} | {:error, Error.t()}
  def pdf(v) do
    with {:ok, bin} <- Storage.get(v.pdf_key),
         {:ok, pdf} <- Sealed.open_file(bin, v.body["file_key"], v.pdf_key) do
      {:ok, pdf}
    else
      _ ->
        {:error,
         Error.new(
           :not_found,
           "the PDF of this version is missing from the object storage or damaged"
         )}
    end
  end

  @doc "The file at object key `<org>/<project>/legal/<lgd>/<ldv>/<file>`; `:other` for any other key."
  @spec file(String.t()) :: {:ok, binary()} | {:error, term()} | :other
  def file(key) do
    with [_org, _prj, "legal", _doc, id, _file] <- String.split(key, "/"),
         true <- Ket.ID.decode(id, "ldv") != :error do
      with %DocumentVersion{} = v <- Repo.get(DocumentVersion, id) || {:error, :not_found},
           {:ok, body} <- Sealed.open(v),
           {:ok, bin} <- Storage.get(key),
           do: Sealed.open_file(bin, body["file_key"], key)
    else
      _ -> :other
    end
  end

  # --- writes -------------------------------------------------------------------------------------------------------

  @doc """
  A new document struct, not inserted: `attrs` `template` (`Ket.Legal.Template`), `env`, `party` (or nil), `vars`,
  `title`, `locale`, dates, `renewal_days`, `tags`. Pins the template version current in `env`.
  """
  @spec new(String.t(), map(), String.t() | nil) ::
          {:ok, Document.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def new(project_id, attrs, by) do
    t = attrs.template

    with :ok <- party_fits(t, attrs[:party]),
         {:ok, v} <- Templates.current(t, attrs.env),
         {:ok, locale} <- locale(v.content, attrs[:locale], settings(project_id)),
         vars = attrs[:vars] || %{},
         :ok <- Render.check_vars(v.content, vars, partial: true) do
      %Document{
        id: Ket.ID.generate("lgd"),
        project_id: project_id,
        env_id: attrs.env.id,
        number: next_number(project_id, t.type),
        type: t.type,
        audience: t.audience,
        template_id: t.id,
        template_version: v.version,
        created_by: by
      }
      |> Document.changeset(%{
        title: attrs[:title] || v.content["locales"][locale]["title"],
        party_id: attrs[:party] && attrs.party.id,
        locale: locale,
        vars: vars,
        tags: attrs[:tags] || [],
        effective_at: attrs[:effective_at],
        expires_at: attrs[:expires_at],
        renewal_days: attrs[:renewal_days]
      })
      |> Ecto.Changeset.apply_action(:insert)
    end
  end

  defp party_fits(%{audience: "customer"} = t, nil),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "#{t.key} is signed by a customer: pass party_id (or a new party in party)"
       )}

  defp party_fits(%{audience: "customer"}, _party), do: :ok
  defp party_fits(_t, nil), do: :ok

  defp party_fits(t, _party),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "#{t.key} is not for a customer (audience #{t.audience}): leave the party out"
       )}

  # the asked locale, the project's default, else the template's
  defp locale(%{"locales" => locs} = content, asked, settings) do
    cond do
      asked == nil and Map.has_key?(locs, settings.default_locale) ->
        {:ok, settings.default_locale}

      asked == nil ->
        {:ok, content["default_locale"]}

      Map.has_key?(locs, asked) ->
        {:ok, asked}

      true ->
        {:error,
         Error.new(
           :invalid_input,
           "the template has no locale #{asked} (it has #{locs |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"
         )}
    end
  end

  # DPA-2026-0001: per project, type and year; the unique index refuses two creates that got the same one
  defp next_number(project_id, type) do
    prefix = "#{@prefix[type]}-#{Date.utc_today().year}-"

    last =
      Repo.one(
        from(d in Document,
          where: d.project_id == ^project_id and like(d.number, ^(prefix <> "%")),
          order_by: [desc: fragment("length(?)", d.number), desc: d.number],
          limit: 1,
          select: d.number
        )
      )

    n = if last, do: last |> String.replace_prefix(prefix, "") |> String.to_integer(), else: 0
    prefix <> String.pad_leading(to_string(n + 1), 4, "0")
  end

  @doc "Inserts a `new/3` document."
  @spec insert(Document.t()) :: {:ok, Document.t()} | {:error, Error.t()}
  def insert(%Document{} = d) do
    d
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:number, name: :legal_documents_project_id_number_index)
    |> Repo.insert()
    |> case do
      {:error, %Ecto.Changeset{}} ->
        {:error,
         Error.new(
           :conflict,
           "another document took the number #{d.number} at the same moment: try again"
         )}

      ok ->
        ok
    end
  end

  @doc """
  Changes a `draft` or `ready` document; it is a draft again until rendered. `attrs` may hold `party_id`, `vars`
  (merged; nil removes one), `update_template: true` (pin the template version current in its env), `locale`, `title`,
  `effective_at`, `expires_at`, `renewal_days` and `tags` (the last two do not touch the text and keep it `ready`).
  """
  @spec update(Document.t(), map()) ::
          {:ok, Document.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(d, attrs) do
    vars =
      d.vars
      |> Map.merge(attrs[:vars] || %{})
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with :ok <- editable(d),
         {:ok, n, content} <- pinned(d, attrs[:update_template]),
         :ok <-
           if(content, do: Render.check_vars(content, vars, partial: true), else: no_vars(vars)),
         {:ok, locale} <-
           if(content,
             do: locale(content, attrs[:locale] || d.locale, nil),
             else: {:ok, d.locale}
           ) do
      patch =
        attrs
        |> Map.take([:title, :party_id, :tags, :effective_at, :expires_at, :renewal_days])
        |> Map.merge(%{vars: vars, locale: locale, template_version: n})

      cs = Document.changeset(d, patch)
      # forced: a render may have made the row `ready` since `d` was read
      cs =
        if text_changed?(d, cs), do: Ecto.Changeset.force_change(cs, :status, "draft"), else: cs

      cs =
        if Map.has_key?(cs.changes, :expires_at) or Map.has_key?(cs.changes, :renewal_days),
          do: Ecto.Changeset.change(cs, renewal_notified_at: nil),
          else: cs

      Repo.update(cs)
    end
  end

  # an uploaded PDF has no text to fill: its facts are only labels
  defp text_changed?(%{template_id: nil}, _cs), do: false

  defp text_changed?(_d, cs),
    do: Map.drop(cs.changes, [:tags, :renewal_days]) != %{}

  defp no_vars(vars) when vars == %{}, do: :ok

  defp no_vars(_),
    do: {:error, Error.new(:invalid_input, "an uploaded document has no variables")}

  defp editable(d) do
    if Document.editable?(d),
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "#{d.number} is #{d.status} and can no longer change: create a new document instead"
         )}
  end

  @doc "The template content a version (or the document's next one) is filled from; nil for an uploaded PDF."
  @spec content(Document.t(), integer() | nil) :: map() | nil
  def content(%{template_id: nil}, _n), do: nil

  def content(d, n) do
    with {:ok, t} <- template(d),
         {:ok, v} <- Templates.version(t, n || d.template_version),
         do: v.content,
         else: (_ -> nil)
  end

  defp pinned(%{template_id: nil}, _), do: {:ok, nil, nil}

  defp pinned(d, true) do
    with {:ok, t} <- template(d),
         {:ok, env} <- Facts.env(d.project_id, d.env_id),
         {:ok, v} <- Templates.current(t, env),
         do: {:ok, v.version, v.content}
  end

  defp pinned(d, _) do
    with {:ok, t} <- template(d),
         {:ok, v} <- Templates.version(t, d.template_version),
         do: {:ok, v.version, v.content}
  end

  # also a deleted template: its documents keep the version they pinned
  defp template(d), do: {:ok, Repo.get!(Ket.Legal.Template, d.template_id)}

  @doc """
  Renders the next version of `d` and uploads its PDF, without a row for it: `target` has `org_id`, `project_id`; `party` a party that is not
  stored yet. `{:ok, built}` for `add_version/3`, or an error naming every variable the text needs and nobody filled.
  """
  @spec build(Document.t(), map(), Ket.Legal.Party.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def build(d, target, party \\ nil)

  def build(%{template_id: nil} = d, _target, _party),
    do:
      {:error, Error.new(:conflict, "#{d.number} is an uploaded PDF: there is nothing to render")}

  def build(d, target, party) do
    settings = settings(d.project_id)
    n = d.current_version + 1

    with :ok <- editable(d),
         {:ok, _, content} <- pinned(d, false),
         :ok <- Render.check_vars(content, d.vars),
         {:ok, party} <- if(party, do: {:ok, party}, else: party(d)),
         {:ok, env} <- Facts.env(d.project_id, d.env_id),
         facts = Facts.snapshot(target.org_id, env, settings),
         ctx = %{
           company: settings.company,
           party: party,
           facts: facts,
           vars: d.vars,
           doc: doc(d, n)
         },
         {:ok, md, missing} <-
           Render.fill(content["locales"][d.locale]["body"], Render.data(content, ctx), d.locale),
         :ok <- complete(d, missing),
         {:ok, out} <-
           Render.pdf(md, %{
             title: d.title,
             lang: d.locale,
             paper: settings.paper,
             footer: "#{d.number} · v#{n}"
           }) do
      out
      |> Map.merge(%{
        based_on: d.updated_at,
        version: n,
        source: "rendered",
        markdown: md,
        facts: facts,
        names: Parties.names(party),
        vars: d.vars
      })
      |> store(d, target.org_id)
    end
  end

  defp party(%{party_id: nil}), do: {:ok, nil}
  defp party(d), do: Parties.get(d.project_id, d.party_id)

  @doc false
  # the `doc.*` values of a render
  def doc(d, version) do
    %{
      "number" => d.number,
      "title" => d.title,
      "type" => d.type,
      "version" => version,
      "locale" => d.locale,
      "date" => Date.to_iso8601(Date.utc_today()),
      "effective_at" => d.effective_at && Date.to_iso8601(d.effective_at),
      "expires_at" => d.expires_at && Date.to_iso8601(d.expires_at)
    }
  end

  defp complete(_d, []), do: :ok

  defp complete(d, missing) do
    where = %{
      "owner" => "legal_settings.update (company)",
      "party" => "legal_parties.update",
      "vars" => "legal_documents.update (vars)",
      "doc" => "legal_documents.update"
    }

    fix =
      missing
      |> Enum.group_by(&(&1 |> String.split(".") |> hd()))
      |> Enum.map_join("; ", fn {root, names} ->
        Enum.join(names, ", ") <> if(where[root], do: " (#{where[root]})", else: "")
      end)

    {:error,
     Error.new(:invalid_input, "#{d.number} prints empty variables, fill them first: #{fix}", %{
       missing: missing
     })}
  end

  @doc """
  Seals the text and uploads the PDF of a built version (`build/3` does; an `upload/1` needs it) for `add_version/3`.
  Slow (key service, object storage): call it outside the write transaction, and the transaction in `or_discard/2`.
  """
  @spec store(map(), Document.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def store(built, d, org_id) do
    id = Ket.ID.generate("ldv")
    key = Enum.join([org_id, d.project_id, "legal", d.id, id, "document.pdf"], "/")

    body = %{
      "markdown" => built[:markdown],
      "vars" => built[:vars] || %{},
      "names" => built[:names] || [],
      "file_key" => Sealed.file_key()
    }

    with {:ok, sealed} <- Sealed.seal(body, id),
         {:ok, _} <- Storage.put(key, Sealed.seal_file(built.pdf, body["file_key"], key)) do
      {:ok,
       built
       |> Map.delete(:pdf)
       |> Map.merge(%{id: id, body: body, pdf_key: key, bytes: byte_size(built.pdf)})
       |> Map.merge(sealed)}
    else
      {:error, %Error{}} = e ->
        e

      {:error, reason} ->
        {:error,
         Error.new(
           :unavailable,
           "the PDF could not be stored (#{inspect(reason)}): check the object storage"
         )}
    end
  end

  @doc """
  The result of `fun`; when it is an error or `fun` raises, the uploaded PDF of `built` (or nil) is deleted. After an
  exception only when no row names it: a commit whose answer got lost may have saved the version.
  """
  @spec or_discard(map() | nil, (-> result)) :: result
        when result: {:ok, term()} | {:error, term()}
  def or_discard(built, fun) do
    result = fun.()
    if built && match?({:error, _}, result), do: Storage.delete(built.pdf_key)
    result
  rescue
    e ->
      # inside a transaction the exception undoes the row
      if built && (Repo.in_transaction?() or unsaved?(built.id)),
        do: Storage.delete(built.pdf_key)

      reraise e, __STACKTRACE__
  end

  # false when the database cannot tell: an orphaned file is better than a lost one
  defp unsaved?(id) do
    not Repo.exists?(from(v in DocumentVersion, where: v.id == ^id))
  rescue
    _ -> false
  end

  @doc "Makes a `store/3`d build the next version of `d` and the document `ready`. Call it in a write transaction."
  @spec add_version(Document.t(), map(), map()) ::
          {:ok, {Document.t(), DocumentVersion.t()}} | {:error, Error.t()}
  def add_version(d, built, meta) do
    with {:ok, d} <- ready(d, built),
         {:ok, v} <-
           %DocumentVersion{
             id: built.id,
             document_id: d.id,
             version: built.version,
             source: built.source,
             template_version: d.template_version,
             locale: d.locale,
             sealed: built.sealed,
             kid: built.kid,
             pdf_key: built.pdf_key,
             sha256: built.sha256,
             bytes: built.bytes,
             pages: built[:pages],
             fields: built[:fields] || [],
             facts: built[:facts],
             note: meta[:note],
             created_by: meta[:by]
           }
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.unique_constraint([:document_id, :version])
           |> Repo.insert()
           |> raced(d),
         do: {:ok, {d, %{v | body: built.body}}}
  end

  defp raced({:error, %Ecto.Changeset{}}, d), do: {:error, changed(d)}
  defp raced(ok, _d), do: ok

  # compare-and-set on the row, not on `d`: an update may commit between its read and this write. A new document is
  # not in the DB while it is built (`based_on` nil)
  defp ready(d, built) do
    set = [current_version: built.version, status: "ready", updated_at: DateTime.utc_now()]
    q = from(x in Document, where: x.id == ^d.id)
    q = if built.based_on, do: where(q, [x], x.updated_at == ^built.based_on), else: q

    case Repo.update_all(q, set: set) do
      {1, _} -> {:ok, struct!(d, set)}
      _ -> {:error, changed(d)}
    end
  end

  defp changed(d),
    do: Error.new(:conflict, "#{d.number} changed while it was rendered: render it again")

  @doc "The built form of an uploaded PDF, checked: a real, unencrypted PDF within the size limit."
  @spec upload(binary()) :: {:ok, map()} | {:error, Error.t()}
  def upload(pdf) do
    max = max_mb()

    cond do
      byte_size(pdf) > max * 1024 * 1024 ->
        {:error,
         Error.new(:payload_too_large, "the PDF is over #{max} MiB (KET_LEGAL_PDF_MAX_MB)")}

      not String.starts_with?(pdf, "%PDF-") or :binary.match(pdf, "%%EOF") == :nomatch ->
        {:error, Error.new(:invalid_input, "the file is not a complete PDF")}

      :binary.match(pdf, "/Encrypt") != :nomatch ->
        {:error,
         Error.new(
           :invalid_input,
           "the PDF is password-protected: signatures cannot be placed on it, upload it without"
         )}

      true ->
        {:ok,
         %{based_on: nil, version: 1, source: "uploaded", pdf: pdf, sha256: Render.sha256(pdf)}}
    end
  end

  @doc "The size limit of an uploaded PDF, MiB (`KET_LEGAL_PDF_MAX_MB`)."
  def max_mb, do: Application.get_env(:ket, :boot, [])[:legal_pdf_max_mb] || 25

  @doc "A document struct for an uploaded PDF, not inserted."
  @spec new_upload(String.t(), map(), String.t() | nil) ::
          {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  def new_upload(project_id, attrs, by) do
    type = attrs[:type] || "custom"

    %Document{
      id: Ket.ID.generate("lgd"),
      project_id: project_id,
      number: next_number(project_id, type),
      type: type,
      audience: "customer",
      created_by: by
    }
    |> Document.changeset(attrs)
    |> Ecto.Changeset.apply_action(:insert)
  end

  @doc """
  Moves `d` from one of the statuses `from` to `to` in the caller's transaction, when it still is at `version` (nil: any).
  """
  @spec move(Document.t(), [String.t()], String.t(), pos_integer() | nil) ::
          {:ok, Document.t()} | {:error, Error.t()}
  def move(d, from, to, version \\ nil) do
    set = [status: to, updated_at: DateTime.utc_now()]
    q = from(x in Document, where: x.id == ^d.id and x.status in ^from)
    q = if version, do: where(q, [x], x.current_version == ^version), else: q

    case Repo.update_all(q, set: set) do
      {1, _} ->
        {:ok, struct!(d, set)}

      _ ->
        now = Repo.get!(Document, d.id)

        {:error,
         Error.new(
           :conflict,
           "#{d.number} is #{now.status} (version #{now.current_version}): this needs it " <>
             Enum.join(from, " or ") <> if(version, do: " at version #{version}", else: "")
         )}
    end
  end

  @doc "Archives a document that is neither out for signature nor public."
  @spec archive(Document.t()) :: {:ok, Document.t()} | {:error, Error.t()}
  def archive(%{status: "out_for_signature"} = d),
    do:
      {:error, Error.new(:conflict, "#{d.number} is out for signature: void it before archiving")}

  def archive(%{status: "archived"} = d), do: {:ok, d}

  def archive(%{published_version: n} = d) when n != nil,
    do:
      {:error,
       Error.new(
         :conflict,
         "#{d.number} is public at its address: take it down with legal_documents.unpublish before archiving"
       )}

  def archive(d) do
    d
    |> Ecto.Changeset.change(status: "archived", archived_at: DateTime.utc_now())
    |> Repo.update()
  end

  @doc """
  Marks the documents whose `renewal_days` before `expires_at` have come (once each; not drafts, archived, void,
  declined or superseded ones) and returns them. `announce` runs in the transaction of each mark: a reminder it
  enqueues is neither lost nor sent twice when the job dies half way.
  """
  @spec renewals(Date.t(), (Document.t() -> term())) :: [Document.t()]
  def renewals(today, announce \\ fn _ -> :ok end) do
    from(d in Document,
      where:
        not is_nil(d.renewal_days) and is_nil(d.renewal_notified_at) and
          d.expires_at >= ^today and d.expires_at <= ^Date.add(today, 365) and
          d.status in ~w(ready out_for_signature signed published)
    )
    |> Repo.all()
    |> Enum.filter(
      &(Date.compare(Date.add(&1.expires_at, -&1.renewal_days), today) != :gt and
          claim(&1, announce))
    )
  end

  # compare-and-set: one node announces it
  defp claim(d, announce) do
    q = from(x in Document, where: x.id == ^d.id and is_nil(x.renewal_notified_at))

    {:ok, claimed?} =
      Repo.transact_write(fn ->
        {n, _} = Repo.update_all(q, set: [renewal_notified_at: DateTime.utc_now()])
        if n == 1, do: announce.(d)
        {:ok, n == 1}
      end)

    claimed?
  end

  @doc "The project's legal settings (defaults when never saved)."
  @spec settings(String.t()) :: Settings.t()
  def settings(project_id),
    do: Repo.get_by(Settings, project_id: project_id) || %Settings{project_id: project_id}
end
