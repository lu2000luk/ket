defmodule Ket.Legal.Envelopes do
  @moduledoc """
  Envelopes of the built-in e-signature (22 §14), the sender's side: `build/4` (checks, seals the signers' data; slow, so
  outside the write transaction) and `insert/1`, `update/3`, `send/3`, `remind/3`, `void/3`, the reads and
  `verify_hash/1`. `Ket.Legal.Signing` is the signers' side, `Ket.Legal.Completion` makes the signed PDF. With an e-sign
  integration as `provider` the same functions hand the vendor's part to `Ket.Legal.Provider`.

  A document is `out_for_signature` while its envelope is open and has one open envelope at most. Declined, it can be
  changed and sent again; voided or expired, it is `ready` again.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Audit, Error, Repo, Storage, Tenancy, Webhooks}
  alias Ket.Compliance.Retention
  alias Ket.DataRequests.Mail
  alias Ket.Repo.Page

  alias Ket.Legal.{
    Authorities,
    Document,
    Documents,
    DocumentVersion,
    Envelope,
    Event,
    Facts,
    Jobs,
    Provider,
    Render,
    RequestFlow,
    Sealed,
    Settings,
    Signature,
    Signer,
    SignText,
    SignTokens,
    Trail
  }

  @roles ~w(owner party witness cc)
  @kinds ~w(signature initials date_signed text)
  @email ~r/\A[^\s@<>"',;:]{1,64}@[^\s@<>"',;:]{1,255}\z/

  def roles, do: @roles
  def field_kinds, do: @kinds

  # --- reads --------------------------------------------------------------------------------------------------------

  @doc "A page of envelopes, newest first; filters `document_id`, `status`."
  def list(project_id, f, page) do
    q = from(e in Envelope, where: e.project_id == ^project_id)
    q = if f[:document_id], do: where(q, [e], e.document_id == ^f.document_id), else: q
    q = if f[:status], do: where(q, [e], e.status == ^f.status), else: q
    Page.query(q, [desc: :inserted_at, desc: :id], page[:limit], page[:after])
  end

  @spec get(String.t(), String.t()) :: {:ok, Envelope.t()} | {:error, Error.t()}
  def get(project_id, id) do
    case Ket.ID.decode(id, "lge") != :error &&
           Repo.get_by(Envelope, id: id, project_id: project_id) do
      %Envelope{} = e -> {:ok, e}
      _ -> {:error, Error.new(:not_found, "no envelope #{inspect(id)} in the project")}
    end
  end

  @doc "The signers of envelopes in order, with their `data` opened, by envelope id."
  @spec signers([Envelope.t()]) :: {:ok, %{String.t() => [Signer.t()]}} | {:error, Error.t()}
  def signers(envelopes) do
    ids = Enum.map(envelopes, & &1.id)

    from(s in Signer, where: s.envelope_id in ^ids, order_by: s.position)
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn s, {:ok, acc} ->
      case Sealed.open(s) do
        {:ok, data} -> {:cont, {:ok, [%{s | data: data} | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, l |> Enum.reverse() |> Enum.group_by(& &1.envelope_id)}
      e -> e
    end
  end

  def signers_of(%Envelope{} = e), do: with({:ok, m} <- signers([e]), do: {:ok, m[e.id] || []})

  @doc "`%{number, title, version}` of the documents of envelopes, by envelope id."
  def subjects(envelopes) do
    ids = Enum.map(envelopes, & &1.id)

    from(e in Envelope,
      join: d in Document,
      on: d.id == e.document_id,
      join: v in DocumentVersion,
      on: v.id == e.document_version_id,
      where: e.id in ^ids,
      select: {e.id, %{number: d.number, title: d.title, version: v.version}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The e-signature options of a project."
  def limits(project_id), do: project_id |> Documents.settings() |> Settings.signing()

  @doc "The newest envelope of a document that is not a draft, nil without one."
  def latest(document_id) do
    Repo.one(
      from(e in Envelope,
        where: e.document_id == ^document_id and e.status != "draft",
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: 1
      )
    )
  end

  @doc "The document and version of an envelope."
  def subject(e) do
    d = Repo.get!(Document, e.document_id)
    v = Repo.get!(DocumentVersion, e.document_version_id)
    with {:ok, body} <- Sealed.open(v), do: {:ok, d, %{v | body: body}}
  end

  @doc "How the owner is called towards signers: the company's legal name, else the project's name."
  def company(%Settings{} = s) do
    s.company["legal_name"] ||
      case Tenancy.get_project(s.project_id) do
        nil -> "Ket"
        p -> p.name
      end
  end

  @doc """
  Whether this install issued the exact file with this SHA-256: `{:ok, %{kind, number, title, version, date}}` (`kind`
  `signed` or `original`; an original counts once it was sent to somebody) or `:error`.
  """
  @spec verify_hash(String.t()) :: {:ok, map()} | :error
  def verify_hash(sha256) do
    signed =
      from(e in Envelope,
        join: d in Document,
        on: d.id == e.document_id,
        join: v in DocumentVersion,
        on: v.id == e.document_version_id,
        where: e.final_sha256 == ^sha256 and e.status == "completed",
        limit: 1,
        select: %{
          kind: "signed",
          number: d.number,
          title: d.title,
          version: v.version,
          date: e.completed_at
        }
      )

    original =
      from(v in DocumentVersion,
        join: e in Envelope,
        on: e.document_version_id == v.id,
        join: d in Document,
        on: d.id == v.document_id,
        where: v.sha256 == ^sha256 and not is_nil(e.sent_at),
        order_by: e.sent_at,
        limit: 1,
        select: %{
          kind: "original",
          number: d.number,
          title: d.title,
          version: v.version,
          date: e.sent_at
        }
      )

    case Repo.one(signed) || Repo.one(original) do
      nil -> :error
      found -> {:ok, found}
    end
  end

  # --- create and update --------------------------------------------------------------------------------------------

  @doc """
  An envelope with its signers, checked and sealed but not stored: `attrs` has `signers` (`role`, `name`, `email`, `title`,
  `verification`, `access_code`, or `member_id` with `auto`), `order`, `message`, `locale`, `expiry_days`,
  `reminder_days`, `reminder_max`, `provider` (default: the project's setting) with `embedded` and `return_url`, and for an
  uploaded PDF `fields` (`signer`: their `position`, the given order with `auto` signers after the others and
  `cc` last).
  """
  @spec build(Document.t(), map(), Actor.t()) :: {:ok, map()} | {:error, Error.t()}
  def build(d, attrs, actor) do
    settings = Documents.settings(d.project_id)
    o = Settings.signing(settings)

    e = %Envelope{
      id: Ket.ID.generate("lge"),
      project_id: d.project_id,
      document_id: d.id,
      created_by: actor.id
    }

    with :ok <- sendable(d),
         {:ok, v} <- Documents.version(d, nil),
         e = %{e | document_version_id: v.id},
         {:ok, e, p} <- provider(e, attrs[:provider] || settings.esign_provider, d),
         {:ok, e} <- options(e, attrs, o, d),
         {:ok, signers} <- build_signers(e, attrs[:signers] || [], settings, o, p),
         :ok <- fits(p, e, signers),
         {:ok, e} <- fields(e, v, attrs[:fields], signers),
         do: {:ok, %{envelope: e, signers: signers}}
  end

  defp provider(e, ref, d) do
    with {:ok, p} <- Provider.choose(d.project_id, mail_env(d), ref),
         do: {:ok, %{e | provider: if(p, do: p.id, else: "ket")}, p}
  end

  defp fits(nil, %{embedded: true}, _signers),
    do:
      invalid(
        "embedded is for an e-signature integration as provider: Ket mails its signing links itself"
      )

  defp fits(nil, _e, _signers), do: :ok
  defp fits(p, e, signers), do: Provider.fits(p, e, signers)

  # who was checked for one provider (codes, members) is not for another
  defp same_provider(%{provider: p}, %{provider: p}, _attrs), do: :ok
  defp same_provider(_old, _new, %{signers: [_ | _]}), do: :ok

  defp same_provider(_old, _new, _attrs),
    do: invalid("provider: send the signers again with it, they are checked for the new one")

  @doc "Stores a `build/3`; call it in a write transaction."
  @spec insert(map()) :: {:ok, Envelope.t()} | {:error, Error.t()}
  def insert(%{envelope: e, signers: signers}) do
    e
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:document_id)
    |> Repo.insert()
    |> case do
      {:ok, e} ->
        Enum.each(signers, &Repo.insert!/1)
        {:ok, e}

      {:error, _} ->
        {:error,
         Error.new(
           :conflict,
           "the document already has an open envelope: void it (legal_envelopes.void) or change that draft " <>
             "(legal_envelopes.update)"
         )}
    end
  end

  @doc """
  The next state of a draft envelope for `store/2`: options in `attrs` replace the old ones, `signers` (when given) all
  signers, and with them the fields of an uploaded PDF.
  """
  @spec rebuild(Envelope.t(), Document.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def rebuild(e, d, attrs) do
    settings = Documents.settings(d.project_id)
    o = Settings.signing(settings)

    old = %{
      order: e.order,
      message: e.message,
      locale: e.locale,
      expiry_days: e.expiry_days,
      reminder_days: e.reminder_days,
      reminder_max: e.reminder_max,
      embedded: e.embedded,
      return_url: e.return_url
    }

    with :ok <- draft(e),
         {:ok, v} <- Documents.version(d, nil),
         {:ok, new, p} <- provider(e, attrs[:provider] || e.provider, d),
         :ok <- same_provider(e, new, attrs),
         {:ok, new} <- options(%{new | document_version_id: v.id}, Map.merge(old, attrs), o, d),
         {:ok, signers} <-
           if(attrs[:signers],
             do: build_signers(e, attrs.signers, settings, o, p),
             else: signers_of(e)
           ),
         :ok <- fits(p, new, signers),
         kept = if(attrs[:signers], do: [], else: e.fields),
         {:ok, new} <- fields(%{new | fields: kept}, v, attrs[:fields], signers),
         do: {:ok, %{old: e, envelope: new, signers: signers, replace?: attrs[:signers] != nil}}
  end

  @doc "Stores a `rebuild/3` over the draft it was made from; call it in a write transaction."
  @spec store(map()) :: {:ok, Envelope.t()} | {:error, Error.t()}
  def store(%{old: old, envelope: e} = built) do
    set =
      e
      |> Map.take(
        ~w(document_version_id provider embedded return_url order message locale expiry_days reminder_days reminder_max
           fields)a
      )
      |> Map.to_list()

    q =
      from(x in Envelope,
        where: x.id == ^e.id and x.status == "draft" and x.updated_at == ^old.updated_at
      )

    case Repo.update_all(q, set: [{:updated_at, DateTime.utc_now()} | set]) do
      {1, _} ->
        if built.replace? do
          Repo.delete_all(from(s in Signer, where: s.envelope_id == ^e.id))
          Enum.each(built.signers, &Repo.insert!/1)
        end

        {:ok, Repo.get!(Envelope, e.id)}

      _ ->
        {:error,
         Error.new(:conflict, "the envelope changed or was sent meanwhile: read it again")}
    end
  end

  defp sendable(%{status: s}) when s in ~w(ready declined), do: :ok

  defp sendable(d) do
    fix =
      case d.status do
        "draft" -> "render it first (legal_documents.render)"
        "out_for_signature" -> "void its open envelope first (legal_envelopes.void)"
        _ -> "create a new document"
      end

    {:error,
     Error.new(:conflict, "#{d.number} is #{d.status} and cannot be sent for signature: #{fix}")}
  end

  defp draft(%{status: "draft"}), do: :ok

  defp draft(e),
    do:
      {:error,
       Error.new(
         :conflict,
         "the envelope is #{e.status}: only a draft can be changed or sent; void it and create a new one"
       )}

  defp options(e, attrs, o, d) do
    pick = fn key -> if is_nil(attrs[key]), do: o[to_string(key)], else: attrs[key] end

    e = %{
      e
      | order: attrs[:order] || "sequential",
        message: blank(attrs[:message]),
        locale:
          SignText.locale([
            attrs[:locale],
            d.locale,
            Documents.settings(d.project_id).default_locale
          ]),
        expiry_days: pick.(:expiry_days),
        reminder_days: pick.(:reminder_days),
        reminder_max: pick.(:reminder_max),
        embedded: attrs[:embedded] == true,
        return_url: blank(attrs[:return_url])
    }

    bad =
      Enum.find(~w(expiry_days reminder_days reminder_max)a, fn k ->
        Map.get(e, k) not in Settings.signing_range(to_string(k))
      end)

    cond do
      bad -> invalid("#{bad} must be #{inspect(Settings.signing_range(to_string(bad)))}")
      e.order not in ~w(sequential parallel) -> invalid("order must be sequential or parallel")
      not web?(e.return_url) -> invalid("return_url must be an http or https URL")
      true -> {:ok, e}
    end
  end

  defp web?(nil), do: true

  defp web?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h}} -> s in ~w(http https) and h not in [nil, ""]
      _ -> false
    end
  end

  defp blank(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))
  defp blank(_), do: nil

  defp invalid(message, details \\ %{}),
    do: {:error, Error.new(:invalid_input, message, details)}

  defp build_signers(e, inputs, settings, o, p) do
    max = o["max_signers"]
    people = Enum.reject(inputs, &(&1[:role] == "cc"))

    cond do
      people == [] ->
        invalid("signers: name at least one signer (a role other than cc)")

      length(inputs) > max ->
        invalid("signers: at most #{max} (legal_settings.update signing.max_signers)")

      true ->
        # who signs without being asked comes last, copies after everybody
        inputs
        |> Enum.with_index(1)
        |> Enum.sort_by(fn {s, i} -> {s[:role] == "cc", s[:auto] == true, i} end)
        |> Enum.with_index(1)
        |> all(fn {{s, given}, position} ->
          build_signer(e, s, {given, position}, settings, {o, p})
        end)
    end
  end

  # every result in order, or the first error
  defp all(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, x} -> {:cont, {:ok, acc ++ [x]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp build_signer(e, s, {given, position}, settings, {o, p}) do
    id = Ket.ID.generate("lgs")
    role = s[:role] || "party"

    with :ok <-
           if(role in @roles,
             do: :ok,
             else: invalid("signers #{given}: role must be one of #{Enum.join(@roles, ", ")}")
           ),
         {:ok, who} <- who(s, role, given, settings),
         {:ok, who} <- at_provider(p, s, who, given),
         :ok <- auto(s, who, given, settings),
         {:ok, verification} <- verification(s, who, role, given, o),
         {:ok, access} <- access(id, s[:access_code], verification, role, given),
         {:ok, data} <- data(p, s, who, access, given),
         {:ok, sealed} <- Sealed.seal(data, id) do
      {:ok,
       struct!(
         %Signer{
           id: id,
           envelope_id: e.id,
           position: position,
           role: role,
           verification: verification,
           member_id: who[:member_id],
           auto: s[:auto] == true,
           access_hash: access,
           data: data
         },
         sealed
       )}
    end
  end

  defp who(%{member_id: id} = s, role, given, settings) when is_binary(id) do
    member = Tenancy.get_member(id)
    name = blank(s[:name]) || (member && blank(member.name))

    cond do
      role == "cc" ->
        invalid("signers #{given}: a cc gets an email, give name and email instead of member_id")

      member == nil or member.disabled_at != nil or not Authorities.member?(settings, id) ->
        invalid(
          "signers #{given}: #{id} is not a signing authority of the project with access to it: add the member with " <>
            "legal_settings.update signing_authorities, or give name and email to sign by email"
        )

      name == nil ->
        invalid("signers #{given}: the member has no name in their profile, give name")

      true ->
        {:ok, %{member_id: id, name: name, email: member.email}}
    end
  end

  defp who(s, _role, given, _settings) do
    {name, email} = {blank(s[:name]), blank(s[:email])}

    cond do
      name == nil or String.length(name) > 100 ->
        invalid("signers #{given}: name needs 1 to 100 characters")

      email == nil or not (email =~ @email) ->
        invalid("signers #{given}: email is not an email address")

      true ->
        {:ok, %{name: name, email: email}}
    end
  end

  # a member signs there by email like everybody else
  defp at_provider(nil, _s, who, _given), do: {:ok, who}

  defp at_provider(_p, %{auto: true}, _who, given),
    do:
      invalid(
        "signers #{given}: auto signs only with Ket's own signature: leave it out, or use provider: ket"
      )

  defp at_provider(_p, _s, who, _given),
    do: {:ok, who |> Map.delete(:member_id) |> Map.put(:provider, true)}

  # only a hash of an access code is kept, except for a vendor, which needs the code itself
  defp data(p, s, who, access, given) do
    data = %{"name" => who.name, "email" => who.email, "title" => blank(s[:title])}

    if p && access do
      code = String.trim(s.access_code)

      with :ok <- Provider.access_code(p, code, given),
           do: {:ok, Map.put(data, "access_code", code)}
    else
      {:ok, data}
    end
  end

  defp auto(%{auto: true}, %{member_id: id}, given, settings) do
    case Authorities.signature(settings, id) do
      {:ok, %{"auto" => true}} ->
        :ok

      {:ok, _} ->
        invalid(
          "signers #{given}: the member has not allowed automatic signing: they store a signature with " <>
            "auto_countersign (legal_settings.set_signature) first"
        )

      error ->
        error
    end
  end

  defp auto(%{auto: true}, _who, given, _settings),
    do: invalid("signers #{given}: auto is for a member (member_id)")

  defp auto(_s, _who, _given, _settings), do: :ok

  defp verification(_s, %{member_id: _}, _role, _given, _o), do: {:ok, "member"}
  # its own ways replace Ket's codes
  defp verification(_s, %{provider: true}, _role, _given, _o), do: {:ok, "provider"}

  defp verification(s, _who, _role, given, o) do
    v = s[:verification] || o["verification"]

    if v in ~w(link_and_code link),
      do: {:ok, v},
      else: invalid("signers #{given}: verification must be link_and_code or link")
  end

  defp access(_id, none, _v, _role, _given) when none in [nil, ""], do: {:ok, nil}

  defp access(id, code, v, role, given) do
    cond do
      v == "member" or role == "cc" ->
        invalid("signers #{given}: access_code is for signers by email")

      String.length(String.trim(code)) not in 4..64 ->
        invalid("signers #{given}: access_code needs 4 to 64 characters")

      true ->
        {:ok, SignTokens.hash(:access, id, code)}
    end
  end

  # --- fields ------------------------------------------------------------------------------------------------------

  # a rendered document's boxes come from its signature tags; only names no bundled font has need the PDF worker
  defp fields(_e, %{source: "rendered"}, [_ | _], _signers),
    do: invalid("fields are for an uploaded PDF: a rendered document has its signature tags")

  # a vendor draws the names itself
  defp fields(%{provider: p} = e, %{source: "rendered"}, _none, _signers) when p != "ket",
    do: {:ok, e}

  defp fields(e, %{source: "rendered"}, _none, signers) do
    text = names(e, signers)
    if Signature.letters?(text), do: {:ok, e}, else: drawable(e, text)
  end

  defp fields(e, v, given, signers) do
    with {:ok, pdf} <- Documents.pdf(v),
         {:ok, %{pages: pages, missing: missing}} <- Render.info(pdf, names(e, signers)),
         :ok <- if(missing == [], do: :ok, else: undrawable(missing)) do
      if given, do: place(e, given, pages, signers), else: {:ok, e}
    end
  end

  defp names(%{provider: "ket"}, signers), do: Enum.map_join(signers, " ", & &1.data["name"])
  defp names(_e, _signers), do: ""

  defp drawable(e, text) do
    with {:ok, %{missing: missing}} <- Render.info(nil, text),
         do: if(missing == [], do: {:ok, e}, else: undrawable(missing))
  end

  defp undrawable(chars),
    do:
      invalid(
        "the PDF fonts cannot draw #{Enum.join(chars, " ")} in a signer's name: write the name in Latin letters, or put " <>
          "a TrueType (.ttf) font that has them into KET_RENDER_FONTS_DIR on every node that runs scripts"
      )

  defp place(_e, given, _pages, _signers) when length(given) > 200,
    do: invalid("fields: at most 200")

  defp place(e, given, pages, signers) do
    with {:ok, boxes} <-
           given |> Enum.with_index(1) |> all(fn {f, i} -> field(f, i, pages, signers) end),
         do: {:ok, %{e | fields: boxes}}
  end

  defp field(f, i, pages, signers) do
    signer = Enum.at(signers, f.signer - 1)

    with :ok <- field_for(f, i, signer),
         :ok <- field_at(f, i, pages),
         :ok <- field_text(f, i, signer) do
      {:ok,
       %{
         "key" => "f#{i}",
         "signer" => signer.id,
         "kind" => f.kind,
         "page" => f.page,
         "x" => f.x,
         "y" => f.y,
         "w" => f.w,
         "h" => f.h,
         "label" => blank(f[:label]),
         "required" => f.kind != "text" or f[:required] != false
       }}
    end
  end

  defp field_for(f, i, signer) do
    cond do
      f.kind not in @kinds ->
        invalid("fields #{i}: kind must be one of #{Enum.join(@kinds, ", ")}")

      f.signer < 1 or signer == nil or signer.role == "cc" ->
        invalid("fields #{i}: there is no signer #{f.signer} to fill it")

      true ->
        :ok
    end
  end

  defp field_at(f, i, pages) do
    case f.page >= 1 && Enum.at(pages, f.page - 1) do
      %{w: w, h: h} ->
        if fits?(f.x, f.w, 20, w) and fits?(f.y, f.h, 8, h),
          do: :ok,
          else:
            invalid(
              "fields #{i}: the box does not fit page #{f.page} (#{round(w)} × #{round(h)} points; at least 20 × 8)"
            )

      _ ->
        invalid("fields #{i}: the PDF has no page #{f.page}, it has #{length(pages)}")
    end
  end

  defp fits?(from, size, min, room), do: size >= min and from >= 0 and from + size <= room + 0.5

  defp field_text(%{kind: "text"} = f, i, signer) do
    cond do
      blank(f[:label]) == nil ->
        invalid("fields #{i}: a text field needs a label, the signer reads it")

      signer.auto ->
        invalid("fields #{i}: a member who signs automatically cannot fill in a text")

      true ->
        :ok
    end
  end

  defp field_text(_f, _i, _signer), do: :ok

  # the boxes of every role, shared out to its signers in turn
  defp assign(%{source: "rendered"} = v, _e, signers) do
    by_role = Enum.group_by(signers, & &1.role)

    v.fields
    |> Enum.map_reduce(%{}, fn f, seen ->
      key = {f["role"], f["kind"]}
      n = seen[key] || 0
      people = by_role[f["role"]] || []
      who = people != [] && Enum.at(people, rem(n, length(people)))

      box =
        f
        |> Map.delete("role")
        |> Map.merge(%{"signer" => who && who.id, "role" => f["role"], "required" => true})

      {box, Map.put(seen, key, n + 1)}
    end)
    |> elem(0)
  end

  defp assign(_v, e, _signers), do: e.fields

  defp placed(v, e, signers) do
    boxes = assign(v, e, signers)
    signing = Enum.reject(signers, &(&1.role == "cc"))
    has = for %{"kind" => "signature", "signer" => id} <- boxes, do: id
    empty = Enum.find(boxes, &(!&1["signer"]))
    without = Enum.find(signing, &(&1.id not in has))

    cond do
      empty ->
        invalid(
          "the document has a #{empty["kind"]} box for the role #{empty["role"]} and the envelope no signer with it: " <>
            "add one (legal_envelopes.update signers)"
        )

      without && v.source == "uploaded" ->
        invalid(
          "#{without.data["name"]} has no signature field on the PDF: place one (legal_envelopes.update fields)"
        )

      without ->
        invalid(
          "the document has no signature box for #{without.data["name"]}: add {% signature \"#{without.role}\" %} to its " <>
            "template once per signer with the role #{without.role}, publish and render it again"
        )

      true ->
        {:ok, Enum.map(boxes, &Map.delete(&1, "role"))}
    end
  end

  # --- send, remind, void ------------------------------------------------------------------------------------------

  @doc "Sends a draft; call it in a write transaction."
  @spec send(Envelope.t(), Actor.t()) :: {:ok, Envelope.t()} | {:error, Error.t()}
  def send(e, actor) do
    d = Repo.get!(Document, e.document_id)

    with :ok <- draft(e),
         :ok <- sendable(d),
         {:ok, v} <- Documents.version(d, nil),
         {:ok, signers} <- signers_of(e),
         {:ok, fields} <- placed(v, e, signers),
         :ok <- ready(e, d, signers),
         {:ok, d} <- Documents.move(d, ~w(ready declined), "out_for_signature", v.version) do
      now = DateTime.utc_now()

      set = [
        status: "sent",
        document_version_id: v.id,
        fields: fields,
        sent_at: now,
        expires_at: DateTime.add(now, e.expiry_days, :day),
        updated_at: now
      ]

      case Repo.update_all(from(x in Envelope, where: x.id == ^e.id and x.status == "draft"),
             set: set
           ) do
        {1, _} ->
          e = struct!(e, set)

          Trail.append(e, %{
            kind: "created",
            actor: e.created_by || "system",
            doc_sha256: v.sha256,
            details: details(e, d, v)
          })

          Trail.append(e, %{
            kind: "sent",
            actor: actor.id || "system",
            doc_sha256: v.sha256,
            details: %{}
          })

          signers |> Enum.filter(&(&1.role == "cc")) |> Enum.each(&copy(e, &1))

          hand_over(e, v.sha256)
          {:ok, Repo.get!(Envelope, e.id)}

        _ ->
          {:error, Error.new(:conflict, "the envelope was sent or changed at the same moment")}
      end
    end
  end

  defp hand_over(%{provider: "ket"} = e, sha), do: advance(e, sha)
  defp hand_over(e, _sha), do: Jobs.provider(e.id, "create")

  # their link works once there is something to send them
  defp copy(e, s) do
    hash = if e.provider == "ket", do: s.id |> SignTokens.link() |> elem(1)
    q = from(x in Signer, where: x.id == ^s.id)
    Repo.update_all(q, set: [status: "copy", token_hash: hash])
  end

  defp details(e, d, v),
    do: %{"document" => d.id, "number" => d.number, "version" => v.version, "order" => e.order}

  # a vendor mails its own links
  defp ready(%{provider: "ket"}, d, signers), do: mail_ready(d, signers)

  defp ready(e, d, _signers),
    do: with({:ok, _} <- Provider.choose(d.project_id, mail_env(d), e.provider), do: :ok)

  defp mail_ready(d, signers) do
    cond do
      Enum.all?(signers, & &1.auto) ->
        :ok

      Mail.base() == "" ->
        no_mail("the signing link needs the public address of this install: set KET_PUBLIC_URL")

      not Mail.available?(mail_env(d)) ->
        no_mail(
          "nothing can send the signing emails: add a default email connection (channel_connections.create) or set KET_SMTP_URL"
        )

      true ->
        :ok
    end
  end

  defp no_mail(why), do: {:error, Error.new(:conflict, why)}

  @doc "The environment whose email connection writes to the signers of a document, nil without one."
  def mail_env(d) do
    case Facts.env(d.project_id, d.env_id) do
      {:ok, env} -> env.id
      _ -> nil
    end
  end

  @doc """
  Asks whoever's turn it is, inside the caller's transaction: everybody at once (`parallel`) or the next one; with nobody
  left to ask, the completion job runs (it also signs for `auto` signers).
  """
  @spec advance(Envelope.t(), String.t()) :: :ok
  def advance(e, doc_sha256) do
    left =
      Repo.all(
        from(s in Signer,
          where:
            s.envelope_id == ^e.id and s.role != "cc" and s.status != "signed" and not s.auto,
          order_by: s.position
        )
      )

    turn = if e.order == "parallel", do: left, else: Enum.take(left, 1)

    if left == [] do
      Jobs.enqueue(Jobs.Complete.new(%{envelope_id: e.id}))
    else
      for %{status: "waiting"} = s <- turn, do: ask(e, s, doc_sha256)
    end

    :ok
  end

  @doc "Makes it the turn of a `waiting` signer: their link works from now on and is mailed."
  def ask(e, s, doc_sha256) do
    now = DateTime.utc_now()
    {_, hash} = if s.verification == "member", do: {nil, nil}, else: SignTokens.link(s.id)

    {1, _} =
      Repo.update_all(from(x in Signer, where: x.id == ^s.id),
        set: [
          status: "notified",
          auto: false,
          token_hash: hash,
          notified_at: now,
          next_reminder_at: first_reminder(e, now),
          updated_at: now
        ]
      )

    Trail.append(e, %{
      kind: "notified",
      actor: "system",
      signer_id: s.id,
      doc_sha256: doc_sha256,
      details: %{}
    })

    Jobs.mail(s.id, "request")
  end

  @doc "When somebody asked at `now` is reminded first, nil for never (nobody is mailed for an `embedded` envelope)."
  def first_reminder(e, now) do
    if e.reminder_days > 0 and e.reminder_max > 0 and not e.embedded,
      do: DateTime.add(now, e.reminder_days, :day)
  end

  @doc """
  Mails the asked signers (or only signer `id`) their link again and forgives them wrong codes: the way out of a lock.
  Once completed, the same for the signed copy.
  """
  @spec remind(Envelope.t(), String.t() | nil, Actor.t()) ::
          {:ok, [Signer.t()]} | {:error, Error.t()}
  def remind(%{embedded: true}, _id, _actor),
    do:
      {:error,
       Error.new(
         :conflict,
         "your app shows this envelope to its signers (embedded): take them there with legal_envelopes.signing_url"
       )}

  def remind(e, id, actor) do
    with {:ok, statuses, mail} <- remindable(e) do
      q = from(s in Signer, where: s.envelope_id == ^e.id and s.status in ^statuses)
      q = if id, do: where(q, [s], s.id == ^id), else: q

      case Repo.all(q) do
        [] ->
          nobody(e, id)

        who ->
          Repo.update_all(q, set: [access_attempts: 0, code_attempts: 0, codes_sent: 0])
          sha = sha256(e)
          Enum.each(who, &reminded(e, &1, actor.id || "system", sha, mail))
          {:ok, who}
      end
    end
  end

  # whom, and with which mail
  defp remindable(%{status: "completed", provider: p}) when p != "ket" do
    {:error,
     Error.new(
       :conflict,
       "the e-signature service mailed the signed copy to its signers, Ket cannot send it again: resend it there, or pass on the file of legal_envelopes.download"
     )}
  end

  defp remindable(%{status: "completed"}), do: {:ok, ["signed", "copy"], "completed"}

  defp remindable(e) do
    if Envelope.open?(e),
      do: {:ok, Signer.asked(), "reminder"},
      else: {:error, Error.new(:conflict, "the envelope is #{e.status}: nobody can be reminded")}
  end

  defp nobody(%{status: "completed"}, id),
    do: {:error, Error.new(:not_found, "the envelope has no signer #{id}")}

  defp nobody(_e, _id) do
    {:error,
     Error.new(
       :conflict,
       "no signer is asked right now: they have signed, or it is not their turn yet"
     )}
  end

  defp reminded(e, s, by, sha, mail \\ "reminder") do
    Trail.append(e, %{kind: "reminded", actor: by, signer_id: s.id, doc_sha256: sha, details: %{}})

    if e.provider == "ket",
      do: Jobs.mail(s.id, mail),
      else: Jobs.provider(e.id, "remind", %{signer_id: s.id})
  end

  @doc false
  def sha256(e), do: Repo.get!(DocumentVersion, e.document_version_id).sha256

  @doc "Ends an envelope before it is completed; call it in a write transaction."
  @spec void(Envelope.t(), String.t() | nil, Actor.t()) ::
          {:ok, Envelope.t()} | {:error, Error.t()}
  def void(e, reason, actor) do
    set = [void_reason: blank(reason)]

    with {:ok, closed} <- close(e, ~w(draft sent in_progress), "voided", set) do
      if e.status != "draft" do
        reopen(e)

        Trail.append(e, %{
          kind: "voided",
          actor: actor.id || "system",
          doc_sha256: sha256(e),
          details: %{}
        })

        withdraw(e)
      end

      {:ok, closed}
    end
  end

  defp withdraw(%{provider: "ket"} = e), do: mail_asked(e, "voided")
  defp withdraw(e), do: Jobs.provider(e.id, "void")

  @doc false
  # to `status` when it still is in one of `from`: whoever comes second loses
  def close(e, from, status, set \\ []) do
    now = DateTime.utc_now()
    set = set ++ [status: status, closed_at: now, updated_at: now]

    case Repo.update_all(from(x in Envelope, where: x.id == ^e.id and x.status in ^from),
           set: set
         ) do
      {1, _} ->
        Repo.update_all(from(s in Signer, where: s.envelope_id == ^e.id),
          set: [next_reminder_at: nil]
        )

        RequestFlow.follow(e.id, status)

        {:ok, struct!(e, set)}

      _ ->
        now = Repo.get(Envelope, e.id)

        {:error,
         Error.new(:conflict, "the envelope is #{(now && now.status) || "deleted"} already")}
    end
  end

  @doc false
  # the document is as it was before it was sent
  def reopen(e) do
    d = Repo.get!(Document, e.document_id)

    if d.status == "out_for_signature",
      do: {:ok, _} = Documents.move(d, ["out_for_signature"], "ready")
  end

  @doc "Queues mail `kind` to everybody by email who was asked before, but `except`."
  def mail_asked(e, kind, except \\ nil) do
    for s <-
          Repo.all(
            from(s in Signer,
              where: s.envelope_id == ^e.id and s.status in ^["signed" | Signer.asked()]
            )
          ),
        s.id != except,
        do: Jobs.mail(s.id, kind)
  end

  # --- time ---------------------------------------------------------------------------------------------------------

  @doc "The hourly work: due reminders, expired envelopes, stuck completions, old closed envelopes."
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ DateTime.utc_now()) do
    each(
      from(e in Envelope,
        where:
          e.provider == "ket" and e.status in ["sent", "in_progress"] and e.expires_at <= ^now
      ),
      &expire/1
    )

    # a vendor may have the last signature: it is asked before anything expires
    Provider.sweep(now)

    due(now)

    # everybody signed but the PDF is not there: its job gave up
    stale = DateTime.add(now, -1, :hour)

    each(
      from(e in Envelope,
        where:
          e.provider == "ket" and e.status in ["sent", "in_progress"] and e.updated_at <= ^stale
      ),
      fn e ->
        left =
          from(s in Signer,
            where:
              s.envelope_id == ^e.id and s.role != "cc" and not s.auto and s.status != "signed"
          )

        if not Repo.exists?(left), do: Jobs.enqueue(Jobs.Complete.new(%{envelope_id: e.id}))
      end
    )

    purge(now)
    :ok
  end

  defp each(q, fun), do: q |> Repo.all() |> Enum.each(fun)

  @doc false
  def expire(e) do
    {:ok, _} =
      Repo.transact_write(fn ->
        # everybody signed in time: the completion only needs longer
        waiting =
          from(s in Signer,
            where:
              s.envelope_id == ^e.id and s.role != "cc" and not s.auto and s.status != "signed"
          )

        with true <- Repo.exists?(waiting),
             {:ok, closed} <- close(e, ~w(sent in_progress), "expired") do
          reopen(e)

          Trail.append(e, %{kind: "expired", actor: "system", doc_sha256: sha256(e), details: %{}})

          announce("legal_document.signature_expired", closed)
          tell_sender(e, "expired")
          end_there(e)
        end

        {:ok, :done}
      end)
  end

  defp end_there(%{provider: "ket"}), do: :ok
  defp end_there(e), do: Jobs.provider(e.id, "void")

  defp due(now) do
    from(s in Signer,
      join: e in Envelope,
      on: e.id == s.envelope_id,
      where:
        s.next_reminder_at <= ^now and e.status in ["sent", "in_progress"] and
          s.status in ^Signer.asked(),
      select: {e, s}
    )
    |> Repo.all()
    |> Enum.each(fn {e, s} -> Repo.transact_write(fn -> {:ok, remind_due(e, s, now)} end) end)
  end

  defp remind_due(e, s, now) do
    next = if s.reminders + 1 < e.reminder_max, do: DateTime.add(now, e.reminder_days, :day)
    # compare-and-set: one node sends it
    q = from(x in Signer, where: x.id == ^s.id and x.next_reminder_at == ^s.next_reminder_at)

    with {1, _} <- Repo.update_all(q, set: [next_reminder_at: next], inc: [reminders: 1]),
         do: reminded(e, s, "system", sha256(e))
  end

  # voided, declined, expired and failed envelopes with everything their signers gave (22 §25)
  defp purge(now) do
    closed = from(e in Envelope, where: e.status in ["voided", "declined", "expired", "failed"])

    for project_id <- Repo.all(from(e in closed, distinct: true, select: e.project_id)) do
      days = (project_id |> Documents.settings() |> Settings.signing())["retention_days"]
      before = DateTime.add(now, -days, :day)

      Repo.delete_all(
        from(e in closed, where: e.project_id == ^project_id and e.closed_at < ^before)
      )
    end
  end

  # --- news ---------------------------------------------------------------------------------------------------------

  @doc "Sends webhook event `type` about the envelope's document."
  def announce(type, e) do
    d = Repo.get!(Document, e.document_id)

    if project = Tenancy.get_project(d.project_id) do
      object =
        d
        |> Ket.Legal.event()
        |> Map.merge(%{envelope_id: e.id, completed_at: e.completed_at, sha256: e.final_sha256})

      Webhooks.enqueue_org(type, project.org_id, %Actor{kind: :system}, object)
    end

    :ok
  end

  @doc "Queues mail `kind` to the member who made the envelope (nobody when it was not a member)."
  def tell_sender(e, kind) do
    if is_binary(e.created_by) and String.starts_with?(e.created_by, "mem_"),
      do: Jobs.enqueue(Jobs.Mail.new(%{envelope_id: e.id, member_id: e.created_by, kind: kind}))
  end

  @doc """
  Tells whoever can help that a member who should sign by themselves no longer may: who made the envelope, or the org's
  owners and admins (`legal:admin`) when that is not a member with access.
  """
  def tell_blocked(e) do
    %{org_id: org} = Tenancy.get_project(e.project_id)

    if String.starts_with?(e.created_by || "", "mem_") and
         Tenancy.member_roles(e.created_by, org, e.project_id) != [] do
      tell_sender(e, "blocked")
    else
      for %{member: %{disabled_at: nil} = m, role: r} <- Tenancy.list_org_members(org),
          r in ["owner", "admin"],
          do: Jobs.enqueue(Jobs.Mail.new(%{envelope_id: e.id, member_id: m.id, kind: "blocked"}))
    end

    :ok
  end

  @doc """
  Compares a completed envelope with the entry its completion left in the audit log (22 §14.4): `:ok`, `:differs`,
  `:missing`, `:expired` (older than the audit log keeps entries) or nil (not completed). Finds a trail that was
  rewritten as a whole, with every hash made anew.
  """
  @spec anchor(Envelope.t()) :: :ok | :differs | :missing | :expired | nil
  def anchor(%{status: "completed"} = e) do
    %{org_id: org} = Tenancy.get_project(e.project_id)

    filters = [
      op: "legal_envelopes.completed",
      resource_type: "legal_envelopes",
      resource_id: e.id
    ]

    {:ok, {entries, _}} = Audit.list(org, filters, 2, nil)
    days = Retention.defaults()["audit_entries"]

    case entries do
      [entry] ->
        if anchored?(e, entry.changes), do: :ok, else: :differs

      [] ->
        if DateTime.diff(DateTime.utc_now(), e.completed_at, :day) >= days,
          do: :expired,
          else: :missing

      _ ->
        :differs
    end
  end

  def anchor(_e), do: nil

  defp anchored?(e, %{
         "final_sha256" => [_, sha],
         "trail_seq" => [_, seq],
         "trail_hash" => [_, hash]
       }) do
    q = from(x in Event, where: x.envelope_id == ^e.id and x.seq == ^seq and x.hash == ^hash)
    sha == e.final_sha256 and Repo.exists?(q)
  end

  defp anchored?(_e, _changes), do: false

  @doc "The signed PDF of a completed envelope."
  @spec final_pdf(Envelope.t()) :: {:ok, binary()} | {:error, Error.t()}
  def final_pdf(%{final_key: nil} = e),
    do: {:error, Error.new(:conflict, "the envelope is #{e.status}: there is no signed PDF yet")}

  def final_pdf(e), do: file(e.final_key, "signed PDF")

  @doc "The certificate file of the e-sign vendor that completed the envelope."
  @spec certificate_pdf(Envelope.t()) :: {:ok, binary()} | {:error, Error.t()}
  def certificate_pdf(%{certificate_key: nil}),
    do:
      {:error,
       Error.new(
         :not_found,
         "the envelope has no certificate file of its own: the signed PDF ends with it"
       )}

  def certificate_pdf(e), do: file(e.certificate_key, "certificate")

  defp file(key, what) do
    case Documents.file(key) do
      {:ok, pdf} ->
        {:ok, pdf}

      _ ->
        {:error,
         Error.new(:not_found, "the #{what} is missing from the object storage or damaged")}
    end
  end

  @doc "A link to the file at `key` of an envelope for `ttl_s` seconds."
  def file_url(key, ttl_s, name), do: Storage.presign_get(key, ttl_s, filename: name)
end
