defmodule Ket.Legal.RequestFlow do
  @moduledoc """
  The life of a request from a request page (22 §16.2-§16.4, `Ket.Legal.Request` type `document`).

  `submit/5` checks the answers, the limits and the captcha and stores the request; what is caught as spam is stored too
  and answered the same. Nobody unverified learns anything: the page after it never depends on who is known here. The
  mailed link (`verify/1`) or code (`code/2`) proves the mailbox. The requester then reads the filled document, may
  change it (`edit/4`), and `confirm/1` decides: a document with `auto` approval is issued at once, everything else
  waits for a member (`Ket.Legal.Requests.decide/4`), also when the email domain or the party is in doubt.

  `issue/1` makes the party, the document and its envelope, and can run again after a crash: it continues with the
  document it made. What stops it goes back to a member with the reason. `follow/2` keeps the request in step with its
  envelope, `sweep/1` expires and erases.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Actor, Analytics, Error, Groups, Integrations, Repo, Storage, Tenancy, Webhooks}
  alias Ket.DataRequests.Captcha
  alias Ket.Ingest.RateLimit

  alias Ket.Legal.{
    Document,
    Documents,
    DocumentVersion,
    Envelope,
    Envelopes,
    Jobs,
    Mail,
    Parties,
    Party,
    Request,
    RequestForm,
    RequestPage,
    RequestPages,
    Requests,
    Sealed,
    Signer,
    SignMail,
    SignTokens,
    Tokens
  }

  # reads of the last day may pass a limit by one when two requests arrive at the same moment
  @day 86_400
  @system %Actor{kind: :system, id: "legal"}

  # --- sending it --------------------------------------------------------------------------------------------------

  @doc """
  Takes the form of offer `o` on the published page `p`: `{:ok, request}`, `{:invalid, errors}` (`RequestForm.parse/4`,
  with `form` and `captcha`) or an error. `client`: `ip`, `user_agent`, `country`.
  """
  def submit(p, o, params, client, locale) do
    f = p.published
    ip = Tokens.ip_hash(p.project_id, RateLimit.ip_bucket(client.ip))
    ttl = f["protection"]["form_ttl_s"]

    with :ok <- open_page(p),
         {:ok, age} <- form_age(p, ttl, params["form_token"]),
         {:ok, body} <- parsed(f, o, params),
         {:ok, recent} <- admit(p, ip),
         :ok <- captcha(p, params["cap-token"], client, recent) do
      hash = Tokens.email_hash(p.project_id, body["email"])
      held = held(p, params, age, hash)

      store(
        %Request{
          id: Ket.ID.generate("lrq"),
          project_id: p.project_id,
          type: "document",
          status: if(held, do: "spam", else: "unverified"),
          reason: held,
          page_id: p.id,
          page_version: p.version,
          template: o.key,
          locale: locale,
          email_hash: hash,
          ip_hash: ip,
          country: client[:country],
          source_hash: Tokens.hash(params["form_token"] <> :erlang.term_to_binary(body)),
          expires_at: DateTime.add(DateTime.utc_now(), f["verification"]["expires_days"], :day)
        },
        body
      )
    end
  end

  defp open_page(%{status: "published"}), do: :ok
  defp open_page(_), do: {:error, Error.new(:gone, "this page takes no new requests")}

  defp form_age(p, ttl, token) do
    with :error <- Tokens.form_age(p.id, p.version, ttl, token),
         do: {:invalid, %{"form" => {"err_form", %{}}}}
  end

  defp parsed(f, o, params),
    do: with({:error, errors} <- RequestForm.parse(f, o, params), do: {:invalid, errors})

  defp admit(p, ip) do
    rate = p.published["protection"]["rate"]
    hour = count(from(r in Request, where: r.page_id == ^p.id and r.ip_hash == ^ip), 3600)

    cond do
      hour >= rate["ip_per_hour"] ->
        limited()

      count(from(r in Request, where: r.page_id == ^p.id and r.ip_hash == ^ip), @day) >=
          rate["ip_per_day"] ->
        limited()

      count(from(r in Request, where: r.page_id == ^p.id), 3600) >= rate["page_per_hour"] ->
        limited()

      true ->
        {:ok, hour}
    end
  end

  defp count(q, s) do
    since = DateTime.add(DateTime.utc_now(), -s)
    Repo.aggregate(from(r in q, where: r.inserted_at > ^since), :count)
  end

  defp limited,
    do:
      {:error,
       Error.new(:rate_limited, "too many requests; try again later", %{retry_after: 3600})}

  defp captcha(p, token, client, recent) do
    client = %{ip: client.ip, user_agent: client[:user_agent], recent: recent}

    case Captcha.check(RequestForm.guard(p), token, client) do
      {:ok, _} -> :ok
      {:error, %{code: :forbidden}} -> {:invalid, %{"captcha" => {"err_captcha", %{}}}}
      error -> error
    end
  end

  # only proven requests count against an address: anybody can type somebody else's
  defp held(p, params, age, hash) do
    open =
      from(r in Request,
        where:
          r.project_id == ^p.project_id and r.email_hash == ^hash and not is_nil(r.verified_at) and
            r.status in ~w(verified needs_review approved signing)
      )

    cond do
      params["reply_url"] not in [nil, ""] ->
        "honeypot"

      age < p.published["protection"]["min_fill_s"] ->
        "too_fast"

      Repo.aggregate(open, :count) >= p.published["protection"]["rate"]["address_open"] ->
        "address_limit"

      true ->
        nil
    end
  end

  defp store(r, body) do
    # sealing may call the key service: before the write transaction
    with {:ok, sealed} <- Sealed.seal(body, r.id) do
      mail? = r.status == "unverified" and mail?(r)
      r = struct!(r, Map.put(sealed, :emails_sent, if(mail?, do: 1, else: 0)))
      row = r |> Ecto.Changeset.change() |> Ecto.Changeset.unique_constraint(:source_hash)

      once(row, body, mail?)
    end
  end

  # the button pressed twice
  defp once(row, body, mail?) do
    with {:error, %Ecto.Changeset{} = cs} <-
           Repo.transact_write(fn -> stored(row, body, mail?) end),
         do: {:ok, Repo.get_by!(Request, source_hash: cs.data.source_hash)}
  end

  defp stored(row, body, mail?) do
    with {:ok, r} <- Repo.insert(row) do
      if mail?, do: mail("request_verify", r)
      {:ok, %{r | body: body}}
    end
  end

  # verification mails per request, and per address and day: a page cannot be used to flood a mailbox
  defp mail?(r) do
    rate = protection(r)["rate"]
    since = DateTime.add(DateTime.utc_now(), -@day)

    sent =
      Repo.all(
        from(x in Request,
          where:
            x.project_id == ^r.project_id and x.email_hash == ^r.email_hash and
              x.inserted_at > ^since,
          select: x.emails_sent
        )
      )

    r.emails_sent < rate["emails_per_request"] and Enum.sum(sent) < rate["emails_per_address_day"]
  end

  defp protection(r), do: RequestPages.of(r).published["protection"]
  defp mail(kind, r), do: Jobs.Mail.enqueue(%{kind: kind, id: r.id})

  # --- the mailbox -------------------------------------------------------------------------------------------------

  @doc "The request of a link of `kind` (`request`, `verify`, `status`), opened."
  @spec by_token(String.t(), term()) :: {:ok, Request.t()} | :error
  def by_token(kind, token) do
    with {:ok, ["lrq_" <> _ = id]} <- Tokens.open(kind, token),
         %Request{type: "document"} = r <- Repo.get(Request, id),
         {:ok, body} <- Sealed.open(r) do
      {:ok, %{r | body: body}}
    else
      _ -> :error
    end
  end

  @doc "Mails a new link or code; `force` (a member) skips the limits. The answer does not say whether one was sent."
  @spec resend(Request.t(), boolean()) :: :ok | {:error, Error.t()}
  def resend(r, force \\ false)

  def resend(%{status: "unverified"} = r, force) do
    if force or mail?(r), do: {:ok, _} = Repo.transact_write(fn -> mail_again(r) end)
    :ok
  end

  def resend(r, true),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{r.id} is #{r.status}: only a request with an unverified address gets a new link or code"
       )}

  def resend(_r, _force), do: :ok

  defp mail_again(r) do
    days = RequestPages.of(r).published["verification"]["expires_days"]
    expires = DateTime.add(DateTime.utc_now(), days, :day)
    q = from(x in Request, where: x.id == ^r.id and x.status == "unverified")

    with {1, _} <- Repo.update_all(q, set: [expires_at: expires], inc: [emails_sent: 1]),
         do: mail("request_verify", r)

    {:ok, :done}
  end

  @doc "Whether the mailed link still works for an unverified request."
  @spec live?(Request.t()) :: boolean()
  def live?(r),
    do: r.status == "unverified" and later?(r.code_expires_at) and later?(r.expires_at)

  defp later?(at), do: at != nil and DateTime.after?(at, DateTime.utc_now())

  @doc "Proves the mailbox through the link; call it from a POST, mail scanners open links."
  @spec verify(Request.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def verify(r) do
    if live?(r),
      do: verified(r),
      else: {:error, Error.new(:not_found, "this link is invalid or has expired")}
  end

  @doc "Proves the mailbox with the code; every try counts, before it is compared."
  @spec code(Request.t(), term()) :: {:ok, Request.t()} | {:error, Error.t()}
  def code(r, code) do
    max = RequestPages.of(r).published["verification"]["code_attempts"]
    now = DateTime.utc_now()
    code = if is_binary(code), do: String.replace(code, ~r/\D/, ""), else: ""

    q =
      from(x in Request,
        where:
          x.id == ^r.id and x.status == "unverified" and x.code_attempts < ^max and
            x.code_expires_at > ^now
      )

    with {1, _} <- Repo.update_all(q, inc: [code_attempts: 1]),
         stored = Repo.one(from(x in Request, where: x.id == ^r.id, select: x.code_hash)),
         true <- SignTokens.same?(Tokens.code_hash(r.id, code), stored) do
      verified(r)
    else
      _ -> {:error, Error.new(:not_found, "this code is wrong or has expired")}
    end
  end

  defp verified(r) do
    now = DateTime.utc_now()
    days = RequestPages.of(r).published["verification"]["expires_days"]

    set = [
      verified_at: now,
      code_hash: nil,
      code_expires_at: nil,
      expires_at: DateTime.add(now, days, :day)
    ]

    Repo.transact_write(fn ->
      with {:ok, r} <- move(r, ["unverified"], "verified", set) do
        event("legal_request.received", r)
        {:ok, r}
      end
    end)
  end

  # compare-and-set: whoever comes second loses
  defp move(r, from, to, set \\ []) do
    set = [status: to, updated_at: DateTime.utc_now()] ++ set

    case Repo.update_all(from(x in Request, where: x.id == ^r.id and x.status in ^from), set: set) do
      {1, _} -> {:ok, struct!(r, set)}
      _ -> {:error, Error.new(:conflict, "#{r.id} is no longer #{Enum.join(from, " or ")}")}
    end
  end

  # --- the requester's turn ----------------------------------------------------------------------------------------

  @doc "The offer a request asked for, with what the page says about it now."
  @spec offer(Request.t()) :: {:ok, map(), map()} | {:error, Error.t()}
  def offer(r) do
    p = RequestPages.of(r)

    # no longer offered: a member decides what was asked for before
    doc =
      Enum.find(p.published["documents"], fn d ->
        d["template"] == r.template or
          match?({:ok, %{key: k}} when k == r.template, RequestForm.offer(p, d))
      end) || %{"template" => r.template, "approval" => "review", "label" => %{}, "help" => %{}}

    with {:ok, o} <- RequestForm.offer(p, doc), do: {:ok, p, o}
  end

  @doc "Changes the answers of a verified request, except the proven address."
  @spec edit(Request.t(), map(), map(), map()) ::
          {:ok, Request.t()} | {:invalid, map()} | {:error, Error.t()}
  def edit(r, p, o, params) do
    with {:ok, body} <-
           with(
             {:error, errors} <- RequestForm.parse(p.published, o, params, r.body["email"]),
             do: {:invalid, errors}
           ),
         {:ok, sealed} <- Sealed.seal(body, r.id),
         {:ok, r} <- move(r, ["verified"], "verified", Map.to_list(sealed)),
         do: {:ok, %{r | body: body}}
  end

  @doc "The document as it stands for the requester (`RequestForm.filled/5`), numbered `DRAFT`."
  @spec preview(Request.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def preview(r, p, o),
    do: RequestForm.filled(p, o, typed_party(r), r.body["vars"], r.locale)

  @doc "Sends a verified request on its way: issued at once, or to a member."
  @spec confirm(Request.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def confirm(%{status: "verified"} = r) do
    with {:ok, p, o} <- offer(r) do
      {domain, group} = domain(p, r)
      {party, id} = party(r)
      set = [party_id: id, expires_at: nil]

      case doubt(domain, party, o.doc["approval"]) do
        nil -> at_once(r, [decided_at: DateTime.utc_now()] ++ set, group)
        reason -> review(r, ["verified"], reason, set, p)
      end
    end
  end

  # sent twice: the page shows how it stands
  def confirm(r), do: {:ok, r}

  defp doubt(:unknown, _party, _approval), do: "domain"
  defp doubt(_domain, :doubt, _approval), do: "party"
  defp doubt(_domain, _party, "auto"), do: nil
  defp doubt(_domain, _party, _approval), do: "approval"

  defp at_once(r, set, group),
    do: with({:ok, r} <- move(r, ["verified"], "approved", set), do: issue(r, group))

  # to a member, who hears about it; the requester gets the address of their status page
  defp review(r, from, reason, set, p) do
    Repo.transact_write(fn ->
      with {:ok, r} <- move(r, from, "needs_review", [reason: reason] ++ set),
           do: tell(r, p)
    end)
  end

  defp tell(r, p) do
    event("legal_request.needs_review", r)

    for name <- p.published["notify"],
        do: Jobs.enqueue(Jobs.Requests.new(%{id: r.id, notify: name}))

    # a member who approved knows; the requester has the mail from before
    if is_nil(r.decided_by), do: mail("request_received", r)
    {:ok, r}
  end

  # --- who is it ---------------------------------------------------------------------------------------------------

  # whether the proven address belongs to the company, and the group it was found by
  defp domain(p, r) do
    v = p.published["verification"]
    mail = RequestForm.domain(r.body["email"])
    site = RequestForm.domain(r.body["company"]["website"])
    group = if v["group_type"], do: group(p, v, mail)

    ok? =
      not v["require_domain_match"] or group != nil or RequestForm.same_domain?(mail, site) or
        Enum.any?(v["allowed_domains"], &(mail == &1 or String.ends_with?(mail, "." <> &1)))

    {if(ok?, do: :ok, else: :unknown), group}
  end

  # the one group whose property is the domain; the analytics store may be down: then a member looks
  defp group(p, v, domain) do
    filter = %{prop: v["group_property"], op: "eq", value: domain}
    opts = [properties: [filter], limit: 2, database: Analytics.database()]

    if not RequestForm.free_mail?(domain) do
      case Groups.list(p.env_id, p.project_id, v["group_type"], opts) do
        {:ok, %{groups: [%{group_key: key}]}} -> %{type: v["group_type"], key: key}
        _ -> nil
      end
    end
  rescue
    e ->
      Logger.warning("legal request: the groups could not be read: #{Exception.message(e)}")
      nil
  end

  # a party you have: `{:ok, id}` by its number and domain or its name and domain, `{:doubt, id}` when only the number
  # fits, `{:ok, nil}` for a new one. What it holds is never shown to the requester nor changed.
  defp party(r) do
    c = r.body["company"]
    mail = RequestForm.domain(r.body["email"])
    mail = if RequestForm.free_mail?(mail), do: nil, else: mail
    at_domain = fn p -> RequestForm.same_domain?(mail, RequestForm.domain(p.website)) end

    parties =
      Repo.all(
        from(p in Party, where: p.project_id == ^r.project_id and is_nil(p.deleted_at))
        |> near(c["registration_number"], mail)
      )

    numbered = Enum.filter(parties, &numbered?(&1, c))
    named = Enum.find(parties, &(at_domain.(&1) and named?(&1, c)))

    case {Enum.find(numbered, at_domain), numbered, named} do
      {%Party{id: id}, _, _} -> {:ok, id}
      {nil, [%Party{id: id} | _], _} -> {:doubt, id}
      {nil, [], %Party{id: id}} -> {:ok, id}
      _ -> {:ok, nil}
    end
  end

  defp numbered?(p, c) do
    number = squeeze(c["registration_number"])

    number != "" and squeeze(p.registration_number) == number and
      (is_nil(p.country) or c["country"] in [nil, p.country])
  end

  # two numbers under one name are two companies
  defp named?(p, c) do
    numbers = Enum.map([p.registration_number, c["registration_number"]], &squeeze/1)
    squeeze(p.legal_name) == squeeze(c["legal_name"]) and ("" in numbers or same?(numbers))
  end

  defp same?([a, b]), do: a == b

  # a first cut in the database, the rest in Elixir
  defp near(q, number, mail) do
    number = plain(number)

    # below a domain its own site is the longer name: the last two labels find both
    site = mail && mail |> String.split(".") |> Enum.take(-2) |> Enum.join(".")

    from(p in q,
      where:
        (^(number != "") and
           fragment(
             "lower(replace(replace(replace(replace(?, ' ', ''), '-', ''), '.', ''), '/', ''))",
             p.registration_number
           ) == ^number) or
          (^(site != nil) and like(p.website, ^"%#{site}%")),
      order_by: p.inserted_at,
      limit: 100
    )
  end

  # as the query above writes a number
  defp plain(nil), do: ""
  defp plain(s), do: s |> String.replace([" ", "-", ".", "/"], "") |> String.downcase()

  defp squeeze(nil), do: ""
  defp squeeze(s), do: s |> String.replace(~r/[^\p{L}\p{N}]/u, "") |> String.downcase()

  # the party as the requester describes it, whoever it is here
  defp typed_party(r) do
    c = r.body["company"]

    person =
      Map.reject(%{"name" => r.body["name"], "email" => r.body["email"]}, fn {_, v} ->
        is_nil(v)
      end)

    signatory = if t = r.body["title"], do: Map.put(person, "title", t), else: person

    %Party{
      id: r.party_id,
      project_id: r.project_id,
      legal_name: c["legal_name"],
      address: c["address"],
      country: c["country"],
      registration_number: c["registration_number"],
      vat_number: c["vat_number"],
      website: c["website"],
      people: %{"signatory" => signatory, "contacts" => [person]}
    }
  end

  # --- issuing -----------------------------------------------------------------------------------------------------

  @doc """
  Makes and sends the document of an `approved` request. Slow, outside a transaction. `{:ok, request}`: `signing`, or
  back at `needs_review` with its `error`.
  """
  @spec issue(Request.t(), map() | nil) :: {:ok, Request.t()} | {:error, Error.t()}
  def issue(r, group \\ nil)

  def issue(%{status: "approved"} = r, group) do
    with {:ok, body} <- Sealed.open(r),
         r = %{r | body: body},
         {:ok, p, o} <- offer(r),
         {:ok, r, d} <- document(r, p, o, group, 3),
         {:ok, r} <- envelope(r, p, d) do
      {:ok, r}
    else
      {:error, e} -> failed(r, e)
    end
  end

  def issue(r, _group), do: {:ok, r}

  @doc "What would stop `issue/1` now, for a member who approves."
  @spec ready(Request.t()) :: :ok | {:error, Error.t()}
  def ready(r) do
    with {:ok, p, o} <- offer(r), {:ok, %{missing: missing}} <- preview(r, p, o) do
      cond do
        missing != [] ->
          {:error,
           Error.new(
             :conflict,
             "the document prints empty values: #{Enum.join(missing, ", ")}. Fill owner.* with legal_settings.update " <>
               "(company), give vars.* a default in the template, or reject the request and say what is missing",
             %{missing: missing}
           )}

        error = mail_error(p) ->
          {:error, error}

        true ->
          :ok
      end
    end
  end

  defp mail_error(p) do
    case Mail.ready(p.env_id) do
      :ok -> nil
      {:error, e} -> e
    end
  end

  # another run (the sweep) may have been faster: then its result counts
  defp failed(r, e) do
    message = if is_struct(e, Error), do: e.message, else: "the data was refused: #{changeset(e)}"

    case Repo.get(Request, r.id) do
      %{status: "approved"} = now ->
        page = RequestPages.of(r)
        review(%{now | body: r.body}, ["approved"], "failed", [error: message], page)

      now ->
        {:ok, %{now | body: r.body}}
    end
  end

  defp changeset(%Ecto.Changeset{errors: [{field, {m, _}} | _]}), do: "#{field} #{m}"
  defp changeset(_), do: "unknown"

  # voided or interrupted before: the document is there already
  defp document(%{document_id: id} = r, _p, _o, _group, _tries) when is_binary(id),
    do: with({:ok, d} <- Documents.get(r.project_id, id), do: {:ok, r, d})

  defp document(r, p, o, group, tries) do
    target = RequestForm.target(p)
    typed = typed_party(r)

    with {:ok, party, new} <- stored_party(r, typed, group),
         locale = RequestForm.doc_locale(o.content, r.locale, Documents.settings(p.project_id)),
         attrs = %{
           template: o.template,
           env: o.env,
           party: party,
           vars: r.body["vars"],
           locale: locale
         },
         {:ok, d} <- Documents.new(p.project_id, attrs, r.decided_by),
         {:ok, built} <- Documents.build(d, target, party) do
      case save(r, d, built, party, new) do
        {:ok, {r, d}} ->
          {:ok, r, d}

        # the number was taken, or another run made the document: then go on with that one
        {:error, %{code: :conflict}} when tries > 1 ->
          %{r | document_id: Repo.get!(Request, r.id).document_id}
          |> document(p, o, group, tries - 1)

        error ->
          error
      end
    end
  end

  defp save(r, d, built, party, new),
    do:
      Documents.or_discard(built, fn ->
        Repo.transact_write(fn -> insert(r, d, built, party, new) end)
      end)

  defp insert(r, d, built, party, new) do
    with {:ok, _} <- insert_party(new),
         {:ok, d} <- Documents.insert(d),
         {:ok, {d, _}} <- Documents.add_version(d, built, %{by: r.decided_by}),
         {:ok, r} <- claim(r, d, party),
         do: {:ok, {r, d}}
  end

  defp insert_party(nil), do: {:ok, nil}
  defp insert_party(new), do: Parties.insert(new)

  # one run makes the document of a request
  defp claim(r, d, party) do
    set = [document_id: d.id, document_version: d.current_version, party_id: party.id]

    q =
      from(x in Request,
        where: x.id == ^r.id and x.status == "approved" and is_nil(x.document_id)
      )

    case Repo.update_all(q, set: set) do
      {1, _} -> {:ok, struct!(r, set)}
      _ -> {:error, Error.new(:conflict, "another run issued the document of #{r.id}")}
    end
  end

  # the document says what the requester typed; the stored party stays as it is
  defp stored_party(%{party_id: id} = r, typed, group) when is_binary(id) do
    case Parties.get(r.project_id, id) do
      {:ok, _} -> {:ok, %{typed | id: id}, nil}
      _ -> stored_party(%{r | party_id: nil}, typed, group)
    end
  end

  defp stored_party(r, typed, group) do
    attrs =
      typed
      |> Map.take(~w(legal_name address country registration_number vat_number website)a)
      |> Map.merge(%{
        signatory: typed.people["signatory"],
        contacts: typed.people["contacts"],
        group_type: group && group.type,
        group_key: group && group.key
      })

    with {:ok, new} <- Parties.new(r.project_id, attrs, r.id), do: {:ok, new, new}
  end

  defp envelope(r, p, d) do
    s = p.published["signing"]
    actor = if r.decided_by, do: %Actor{kind: :member, id: r.decided_by}, else: @system

    party = %{role: "party", name: r.body["name"], email: r.body["email"], title: r.body["title"]}

    with {:ok, v} <- Documents.version(d, nil),
         attrs = %{
           signers: [party | owner(r, v, s)],
           locale: r.locale,
           expiry_days: s["expiry_days"],
           message: r.body["answer"],
           # seam (#427): nil is the project's default e-signature
           provider: if(s["provider"] == "ket", do: "ket")
         },
         # nobody is told that a machine sent it
         {:ok, built} <- Envelopes.build(d, attrs, %{actor | id: r.decided_by}),
         do: Repo.transact_write(fn -> out(r, built, actor) end)
  end

  defp out(r, built, actor) do
    with {:ok, e} <- Envelopes.insert(built),
         {:ok, e} <- Envelopes.send(e, actor),
         do: move(r, ["approved"], "signing", envelope_id: e.id, error: nil, reason: nil)
  end

  # your side, when the text has a box for it
  defp owner(r, v, s) do
    if Enum.any?(v.fields, &(&1["role"] == "owner")) do
      id = RequestForm.signer_id(s, Documents.settings(r.project_id))
      [%{role: "owner", member_id: id, auto: s["countersign"] == "auto"}]
    else
      []
    end
  end

  @doc """
  The envelope `envelope_id` ended as `status`: its request follows, in the same transaction. Voided, a member decides
  again: approving sends the same document once more. `failed` (the e-signature service reported an error) does the same
  with the envelope's error, and tells the members, who did not end it themselves.
  """
  @spec follow(String.t(), String.t()) :: :ok
  def follow(envelope_id, status) do
    r = Repo.get_by(Request, envelope_id: envelope_id, status: "signing")

    case r && status do
      "completed" -> move(r, ["signing"], "signed", reason: nil)
      "expired" -> move(r, ["signing"], "expired")
      "declined" -> move(r, ["signing"], "rejected", reason: "declined")
      "voided" -> voided(r)
      "failed" -> refused(r)
      _ -> nil
    end

    :ok
  end

  defp voided(r) do
    with {:ok, r} <- move(r, ["signing"], "needs_review", reason: "voided"),
         do: event("legal_request.needs_review", r)
  end

  defp refused(r) do
    error =
      Repo.get!(Envelope, r.envelope_id).error || "the e-signature service reported an error"

    with {:ok, r} <- move(r, ["signing"], "needs_review", reason: "failed", error: error),
         do: tell(r, RequestPages.of(r))
  end

  @doc "The e-signature service that mails the requester their link, nil when Ket itself does."
  @spec service(Request.t()) :: String.t() | nil
  def service(r) do
    case r.envelope_id && Repo.get(Envelope, r.envelope_id) do
      %{provider: ref} when ref != "ket" -> service_title(r.project_id, ref)
      _ -> nil
    end
  end

  # the integration may be gone since: then the company stands for it
  defp service_title(project_id, ref) do
    target = %{
      org_id: Tenancy.get_project(project_id).org_id,
      project_id: project_id,
      env_id: nil
    }

    with {:ok, %{kind: kind}} <- Integrations.get(target, ref),
         %{title: title} <- Enum.find(Integrations.kinds(), &(&1.kind == kind)) do
      title
    else
      _ -> Mail.company(project_id)
    end
  end

  @doc "The signed PDF of a request that was signed at a service, whose signers have no signature page here."
  @spec signed_pdf(Request.t()) :: {:ok, binary()} | {:error, Error.t()}
  def signed_pdf(r), do: Envelope |> Repo.get!(r.envelope_id) |> Envelopes.final_pdf()

  @doc "The signing link of the requester while it is their turn, `:signed` once they have, nil before."
  @spec sign_url(Request.t()) :: String.t() | :signed | nil
  def sign_url(r) do
    case signer(r) do
      %{status: "signed"} -> :signed
      %{token_hash: hash} = s when hash != nil -> SignMail.url(s)
      _ -> nil
    end
  end

  @doc "The requester's signature page, which has the signed PDF once everybody signed (after its own check)."
  @spec party_url(Request.t()) :: String.t()
  def party_url(r), do: r |> signer() |> SignMail.url()

  defp signer(%{envelope_id: nil}), do: nil

  defp signer(%{envelope_id: id}),
    do: Repo.one(from(s in Signer, where: s.envelope_id == ^id and s.role == "party", limit: 1))

  # --- time --------------------------------------------------------------------------------------------------------

  @doc "The hourly work: unfinished requests expire, interrupted ones go on, those without a signature are erased."
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ DateTime.utc_now()) do
    Repo.update_all(
      from(r in Request,
        where:
          r.type == "document" and r.status in ~w(unverified verified) and r.expires_at <= ^now
      ),
      set: [status: "expired", updated_at: now]
    )

    stuck = DateTime.add(now, -10, :minute)

    from(r in Request,
      where: r.type == "document" and r.status == "approved" and r.updated_at <= ^stuck
    )
    |> Repo.all()
    |> Enum.each(&issue/1)

    erase(now)
  end

  defp erase(now) do
    ended =
      from(r in Request, where: r.type == "document" and r.status in ~w(rejected expired spam))

    for id <- Repo.all(from(r in ended, distinct: true, select: r.page_id)),
        p = Repo.get(RequestPage, id) do
      before = DateTime.add(now, -p.published["protection"]["retention_days"], :day)

      from(r in ended, where: r.page_id == ^id and r.updated_at <= ^before)
      |> Repo.all()
      |> Enum.each(&erase_one/1)
    end

    :ok
  end

  # with it go the document it made, unless that was signed after all, and the party, unless that has other documents
  defp erase_one(r) do
    {:ok, files} =
      Repo.transact_write(fn ->
        {:ok, _} = Repo.delete(r)
        files = erase_document(r.document_id)

        with id when is_binary(id) <- r.party_id,
             {:ok, %{created_by: by} = party} when by == r.id <- Parties.get(r.project_id, id),
             do: Parties.delete(party)

        {:ok, files}
      end)

    # their keys went with the versions: a file that stays after a crash or an error cannot be read
    for key <- files, {:error, why} <- [Storage.delete(key)] do
      Logger.warning("the PDF of an erased legal request was not deleted: #{inspect(why)}")
    end
  end

  # its versions, envelopes and signers go with it
  defp erase_document(nil), do: []

  defp erase_document(id) do
    files = Repo.all(from(v in DocumentVersion, where: v.document_id == ^id, select: v.pdf_key))
    signed = from(e in Envelope, where: e.document_id == ^id and e.status == "completed")

    unsigned =
      from(d in Document,
        where: d.id == ^id and d.status in ~w(draft ready declined void archived)
      )

    if not Repo.exists?(signed) and match?({1, _}, Repo.delete_all(unsigned)),
      do: files,
      else: []
  end

  # --- news --------------------------------------------------------------------------------------------------------

  defp event(type, r) do
    if project = Tenancy.get_project(r.project_id),
      do: Webhooks.enqueue_org(type, project.org_id, %Actor{kind: :system}, Requests.event(r))
  end
end
