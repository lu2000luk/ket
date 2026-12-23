defmodule KetWeb.LegalRequestsTest do
  # Legal request pages end to end (22 §16, #428), as a browser without JavaScript uses them: asking, proving the
  # mailbox by link or code, the checked document, automatic and reviewed approval through the built-in e-signature,
  # rejection, the status page, limits and answers that tell nobody who is known. The flows the Playwright suite of
  # apps/web/e2e/sign replays are recorded here (KET_WRITE_FIXTURES=1 writes them). Not async: app env and Oban.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  import Ket.Test.LegalSigningFixture,
    only: [start: 1, run: 3, run!: 2, run!: 3, run!: 4, strokes: 0, verified!: 1, new_browser: 0]

  import Plug.Conn
  import Plug.Test

  alias Ket.{Audit, Repo, Storage}
  alias Ket.Integrations.Integration

  alias Ket.Legal.{
    Document,
    Documents,
    DocumentVersion,
    Envelope,
    Envelopes,
    Event,
    Party,
    Request,
    RequestCopy,
    RequestFlow,
    RequestHtml,
    Signer,
    Tokens
  }

  alias Ket.Test.DataRequestsFixture, as: Mails
  alias Ket.Test.LegalSigningFixture, as: Sign

  @moduletag :tmp_dir
  @moduletag :capture_log
  @recordings "../apps/web/e2e/sign/requests.json"
  @page "/p/v1/legal/acme/app/request/dpa"

  @answers %{
    "legal_name" => "Example GmbH",
    "address" => "Beispielweg 1\n10115 Berlin",
    "country" => "DE",
    "registration_number" => "HRB 12345",
    "website" => "example.com",
    "signatory_name" => "Erika Muster",
    "signatory_title" => "CEO",
    "email" => "erika@example.com"
  }

  setup %{tmp_dir: dir} do
    Process.put(:flows, [])
    c = start(dir)

    company = %{
      "legal_name" => "Acme Ltd",
      "address" => "1 Main Street\nDublin",
      "email" => "hi@acme.example",
      "privacy_email" => "privacy@acme.example"
    }

    run!(c, "legal_settings.update", %{"company" => company})
    {:ok, c}
  end

  # --- the page and the browser ------------------------------------------------------------------------------------

  defp page!(c, parts \\ %{}) do
    protection =
      Map.merge(
        %{"min_fill_s" => 0, "rate" => %{"ip_per_hour" => 1000, "ip_per_day" => 1000}},
        parts["protection"] || %{}
      )

    input =
      Map.merge(%{"name" => "DPA requests", "slug" => "dpa", "env_id" => c.env}, parts)
      |> Map.put("protection", protection)

    p = run!(c, "legal_request_pages.create", input)
    assert p.status == "draft" and p.version == 0
    run!(c, "legal_request_pages.publish", %{"id" => p.id})
  end

  defp auto(more \\ %{}),
    do: Map.merge(%{"documents" => [%{"template" => "ket-dpa", "approval" => "auto"}]}, more)

  defp store_signature(c) do
    sig = %{"kind" => "drawn", "name" => "Jo Doe", "strokes" => strokes()}

    run!(c, "legal_settings.set_signature", Map.put(sig, "auto_countersign", true), c.boss)
  end

  # a flow of the recordings: every exchange until the next `flow/1`
  defp flow(name), do: Process.put(:flows, [{name, []} | Process.get(:flows)])

  defp record(conn, fields \\ nil) do
    with [{name, l} | rest] <- Process.get(:flows),
         do: Process.put(:flows, [{name, [{conn, fields} | l]} | rest])

    conn
  end

  defp go(path, headers \\ []) do
    path = String.replace_prefix(path, "https://ket.example.com", "")
    headers = [{"accept", "text/html"} | headers]
    :get |> conn(path) |> Mails.send_conn(headers: headers) |> record()
  end

  # the answers a browser sends of the `n`-th post form: what is in it, then `fields`
  defp send_form(from, fields \\ %{}, n \\ 0, opts \\ []) do
    form = ~r/<form method="post".*?<\/form>/s |> Regex.scan(from.resp_body) |> Enum.at(n) |> hd()

    inputs =
      for [tag] <- Regex.scan(~r/<input [^>]*>/, form),
          name = attr(tag, "name"),
          not (tag =~ ~s(type="checkbox")) or tag =~ " checked",
          into: %{},
          do: {name, attr(tag, "value") || ""}

    areas =
      for [_, name, v] <-
            Regex.scan(~r/<textarea[^>]* name="([^"]+)"[^>]*>\n(.*?)<\/textarea>/s, form),
          into: %{},
          do: {name, unescape(v)}

    selects =
      for [_, name, options] <-
            Regex.scan(~r/<select[^>]* name="([^"]+)"[^>]*>(.*?)<\/select>/s, form),
          into: %{} do
        {name,
         options
         |> then(&Regex.run(~r/value="([^"]*)" selected/, &1))
         |> List.wrap()
         |> Enum.at(1, "")}
      end

    fields = inputs |> Map.merge(areas) |> Map.merge(selects) |> Map.merge(fields)
    to = attr(List.first(Regex.run(~r/<form[^>]*>/, form)), "action") || path(from)

    :post
    |> conn(to, URI.encode_query(fields))
    |> Mails.send_conn(
      headers: [{"content-type", "application/x-www-form-urlencoded"}],
      ip: opts[:ip]
    )
    |> record(fields)
  end

  defp path(%{request_path: p, query_string: ""}), do: p
  defp path(%{request_path: p, query_string: q}), do: p <> "?" <> q

  defp attr(tag, name) do
    with [_, v] <- Regex.run(~r/ #{name}="([^"]*)"/, tag), do: unescape(v)
  end

  defp unescape(s) do
    for {a, b} <- [{"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&#39;", "'"}, {"&amp;", "&"}],
        reduce: s,
        do: (s -> String.replace(s, a, b))
  end

  defp to(conn) do
    assert conn.status == 303, conn.resp_body
    conn |> get_resp_header("location") |> hd()
  end

  defp follow(conn), do: conn |> to() |> go()

  defp h1(conn),
    do: ~r/<h1[^>]*>(.*?)<\/h1>/s |> Regex.run(conn.resp_body) |> List.last() |> unescape()

  defp text(key, values \\ %{}),
    do: RequestCopy.text(%{}, "en", key, Map.put(values, "company", "Acme Ltd"))

  defp escaped(key, values \\ %{}), do: key |> text(values) |> Plug.HTML.html_escape()

  defp ask(answers \\ @answers, opts \\ []), do: @page |> go() |> send_form(answers, 0, opts)

  defp mail_link(mail, kind),
    do:
      ~r{https://ket\.example\.com(/p/v1/legal/#{kind}/[\w-]+)}
      |> Regex.run(mail.text)
      |> List.last()

  # through the mailed link to the status page
  defp proven(answers \\ @answers) do
    ask(answers) |> to()
    Mails.drain()
    [mail] = Mails.mails()
    mail |> mail_link("request") |> go() |> send_form() |> follow()
  end

  defp request, do: Repo.one!(from(r in Request, order_by: [desc: r.inserted_at], limit: 1))
  defp req(c), do: run!(c, "legal_requests.get", %{"id" => request().id})

  defp set(id, fields),
    do: {1, _} = Repo.update_all(from(r in Request, where: r.id == ^id), set: fields)

  defp ago(n, unit), do: DateTime.add(DateTime.utc_now(), -n, unit)

  defp events(type) do
    for %{args: %{"type" => ^type} = a} <- Repo.all(from(j in Oban.Job, select: %{args: j.args})),
        do: a["object"]
  end

  # --- the flows ---------------------------------------------------------------------------------------------------

  test "auto approval: asked, proven by link, checked, signed by both, on the status page", c do
    store_signature(c)
    page!(c, auto(%{"signing" => %{"countersign" => "auto"}}))
    flow("auto")

    p = go(@page)
    assert p.status == 200 and h1(p) == text("title")
    # one document: no choice; only what the page asks for
    refute p.resp_body =~ ~s(type="radio") or p.resp_body =~ "vat_number" or
             p.resp_body =~ "<script"

    [csp] = get_resp_header(p, "content-security-policy")

    assert csp =~ "default-src 'none'" and csp =~ "frame-ancestors 'none'" and
             not (csp =~ "script-src")

    assert get_resp_header(p, "x-robots-tag") == ["noindex"]
    assert get_resp_header(p, "cache-control") == ["no-store"]

    # every mistake at once, what was typed stays
    bad = %{@answers | "legal_name" => "", "country" => "", "email" => "erika"}
    e = send_form(p, Map.put(bad, "country", "XX"))
    assert e.status == 422

    for key <- ~w(err_summary err_required err_country err_email),
        do: assert(e.resp_body =~ escaped(key))

    assert e.resp_body =~ "Beispielweg 1\n10115 Berlin" and e.resp_body =~ ~s(aria-invalid="true")
    assert Repo.aggregate(Request, :count) == 0

    sent = send_form(e, @answers)
    # the button twice: one request, one mail
    again = send_form(e, @answers)
    assert to(sent) =~ "/p/v1/legal/request/" and Repo.aggregate(Request, :count) == 1
    assert to(again) == to(sent)
    unrecord()

    s = follow(sent)
    # the address is not repeated, and nothing typed is in the unproven mail
    refute s.resp_body =~ "erika" or s.resp_body =~ "Example GmbH"
    Mails.drain()
    assert [%{to: "erika@example.com"} = mail] = Mails.mails()
    refute mail.text =~ "Erika" or mail.text =~ "Example GmbH"
    assert %{status: "unverified", verified_at: nil} = req(c)
    assert events("legal_request.received") == []

    # opening the link proves nothing, a scanner does it too
    v = mail |> mail_link("request") |> go()
    assert h1(v) == text("verify") and req(c).status == "unverified"

    check = v |> send_form() |> follow()
    assert h1(check) == text("check") and req(c).status == "verified"

    assert [%{"type" => "document", "template" => "ket-dpa", "page_id" => _} = event] =
             events("legal_request.received")

    refute inspect(event) =~ "xample"

    # the filled document of both
    assert check.resp_body =~ "Example GmbH" and check.resp_body =~ "Acme Ltd"
    assert check.resp_body =~ "HRB 12345" and check.resp_body =~ "DRAFT"
    status = check.request_path
    pdf = go(status <> "/preview.pdf")
    unrecord()
    assert "%PDF" <> _ = pdf.resp_body

    # a changed answer; the proven address cannot change
    edit = go(status <> "/edit")
    assert edit.resp_body =~ "erika@example.com" and not (edit.resp_body =~ ~s(name="email"))
    send_form(edit, %{"email" => "other@example.com"})
    unrecord()
    p = send_form(edit, %{"signatory_title" => "CTO"})
    check = follow(p)
    assert check.resp_body =~ "CTO"
    assert %{email: "erika@example.com", title: "CTO"} = req(c)

    # on: made and sent, straight to its signature page
    signing = send_form(check)
    assert to(signing) =~ "https://ket.example.com/p/v1/sign/"
    r = req(c)

    assert %{
             status: "signing",
             envelope_id: "lge_" <> _,
             document_id: "lgd_" <> _,
             party_name: "Example GmbH"
           } = r

    p = go(status)
    assert h1(p) == text("signing") and p.resp_body =~ escaped("signing_button")
    assert p.resp_body =~ "DPA-"
    # nothing is made twice
    assert send_form(check).status == 303
    unrecord()
    assert Repo.aggregate(Document, :count) == 1

    # the built-in signature, then ours by itself
    Mails.drain()
    assert [%{to: "erika@example.com"}] = Mails.mails()
    new_browser()
    sign = signing |> to() |> String.replace_prefix("https://ket.example.com", "")
    sign |> verified!() |> Sign.post("sign", name: "Erika Muster", consent: "1") |> Sign.follow()
    Mails.drain()
    Mails.mails()

    assert %{status: "signed"} = req(c)
    flow("signed")
    p = go(status)
    assert h1(p) == text("signed") and p.resp_body =~ "/signed.pdf"

    kinds =
      Repo.all(
        from(e in Event, where: e.envelope_id == ^r.envelope_id, order_by: e.seq, select: e.kind)
      )

    assert "countersigned_auto" in kinds and List.last(kinds) == "completed"

    party = run!(c, "legal_parties.get", %{"id" => r.party_id})
    assert %{legal_name: "Example GmbH", website: "https://example.com"} = party
    refute inspect(Repo.all(Audit.Entry), limit: :infinity) =~ "erika@example.com"

    # --- a page with a domain match, a code and a member's approval
    flow("review")

    run!(c, "legal_request_pages.update", %{
      "id" => "dpa",
      "documents" => [
        %{"template" => "ket-dpa"},
        %{"template" => "ket-baa", "approval" => "auto"}
      ],
      "verification" => %{"email" => "code", "require_domain_match" => true},
      "custom_fields" => [
        %{"key" => "po", "kind" => "text", "label" => %{"en" => "Purchase order"}},
        %{"key" => "hq", "kind" => "checkbox", "label" => %{"en" => "We have more than 50 staff"}}
      ]
    })

    run!(c, "legal_request_pages.publish", %{"id" => "dpa"})
    pick = go(@page)
    assert h1(pick) == text("title") and length(Regex.scan(~r/type="radio"/, pick.resp_body)) == 2
    form = go(@page <> "?document=ket-dpa")

    answers =
      Map.merge(@answers, %{
        "custom.po" => "PO 7",
        "custom.hq" => "1",
        "legal_name" => "Muster AG"
      })

    # refused by what was typed alone
    refused = send_form(form, %{answers | "email" => "erika@other.example"})

    assert refused.status == 422 and
             refused.resp_body =~ escaped("err_domain", %{"domain" => "example.com"})

    free = send_form(form, %{answers | "email" => "erika@gmail.com"})
    assert free.resp_body =~ escaped("err_free_mail", %{"domain" => "gmail.com"})
    unrecord()

    sent = refused |> send_form(%{answers | "email" => "max@example.com"}) |> follow()
    assert sent.resp_body =~ ~s(autocomplete="one-time-code")
    Mails.drain()
    assert [%{to: "max@example.com"} = mail] = Mails.mails()
    code = Mails.code(mail)
    wrong = if code == "000000", do: "111111", else: "000000"
    bad = send_form(sent, %{"code" => wrong})
    assert bad.status == 422 and bad.resp_body =~ escaped("err_code")
    # typed as people type it
    check =
      bad
      |> send_form(%{"code" => String.slice(code, 0, 3) <> " " <> String.slice(code, 3, 3)})
      |> follow()

    p = check |> send_form() |> follow()
    assert h1(p) == text("needs_review")

    assert %{status: "needs_review", reason: "approval", custom: %{"po" => "PO 7", "hq" => true}} =
             r = req(c)

    assert [%{"reason" => "approval"} = event] = events("legal_request.needs_review")
    refute inspect(event) =~ "uster"
    Mails.drain()
    assert [%{to: "max@example.com"} = mail] = Mails.mails()
    assert mail |> mail_link("status") |> go() |> h1() == text("needs_review")
    unrecord()

    # approved by a member: a job issues it with the message
    assert %{status: "approved", decided_by: by} =
             run!(c, "legal_requests.approve", %{"id" => r.id, "answer" => "Thanks, Max."})

    assert by == c.admin.id
    p = go(p.request_path)
    assert h1(p) == text("approved")
    Mails.drain()
    assert [%{to: "max@example.com"} = mail] = Mails.mails()
    assert mail.text =~ "Thanks, Max." and mail.text =~ "/p/v1/sign/"
    assert %{status: "signing", reason: nil} = req(c)
    # the known company by its number and domain, as it was before
    assert req(c).party_id == party.id
    assert run!(c, "legal_parties.get", %{"id" => party.id}).legal_name == "Example GmbH"

    # --- and one that is refused
    flow("rejected")
    more = %{"signatory_name" => "Ada", "email" => "ada@example.com"}
    sent = @page <> "?document=ket-dpa&lang=en"
    sent = sent |> go() |> send_form(Map.merge(answers, more)) |> follow()
    Mails.drain()
    [mail] = Mails.mails()
    p = sent |> send_form(%{"code" => Mails.code(mail)}) |> follow() |> send_form() |> follow()
    Mails.drain()
    Mails.mails()
    r = req(c)

    assert {:error, %{code: :invalid_input, message: m}} =
             run(c, "legal_requests.reject", %{"id" => r.id})

    assert m =~ "give the reason"
    why = "We have **no contract** with you yet. <b>Ask sales</b>."
    run!(c, "legal_requests.reject", %{"id" => r.id, "answer" => why})
    assert {:error, %{code: :conflict}} = run(c, "legal_requests.approve", %{"id" => r.id})
    p = go(p.request_path)
    assert h1(p) == text("rejected") and p.resp_body =~ "<strong>no contract</strong>"
    refute p.resp_body =~ "<b>Ask"
    Mails.drain()
    assert [%{to: "ada@example.com", text: text}] = Mails.mails()
    assert text =~ "no contract"

    subscription(c)
    recorded()
  end

  # sub-processor changes (#425) with the same browser: a subscription with double opt-in, an objection
  defp subscription(c) do
    flow("subscribe")

    %{id: id} =
      run!(c, "legal_documents.create", %{"template" => "ket-subprocessors", "render" => true})

    run!(c, "legal_documents.publish", %{"id" => id})
    p = go("/p/v1/legal/acme/app/subprocessors/subscribe")
    done = send_form(p, %{"email" => "eva@example.com"})
    assert done.status == 200
    Mails.drain()
    [mail] = Mails.mails()
    p = mail |> mail_link("subscription") |> go() |> send_form()
    assert p.status == 200

    flow("objection")
    %{subscribers: [%{id: sub}]} = run!(c, "subprocessor_subscribers.list")
    v = Repo.get_by!(Ket.Legal.DocumentVersion, document_id: id, version: 1)
    day = Date.utc_today() |> Date.add(14) |> Date.to_iso8601()

    {1, _} =
      Repo.update_all(from(x in Ket.Legal.DocumentVersion, where: x.id == ^v.id),
        set: [notice: %{"effective_at" => day}]
      )

    p = go("/p/v1/legal/objection/" <> Tokens.sign("objection", [v.id, sub]))
    assert p.status == 200
    p = send_form(p, %{"text" => "The new host is outside the EU.", "name" => "Eva"})
    assert p.status == 200
    %{requests: [r | _]} = run!(c, "legal_requests.list", %{"type" => "objection"})
    assert r.text =~ "outside the EU"
  end

  # --- doubts and ends ---------------------------------------------------------------------------------------------

  test "a doubt about the domain or the party goes to a member, and only the proven requester sees how it stands",
       c do
    page!(
      c,
      auto(%{
        "verification" => %{
          "require_domain_match" => true,
          "allowed_domains" => ["www.partner.example"]
        }
      })
    )

    # the page does not tell which domains are allowed: the same answer, then a member looks
    p = proven(%{@answers | "email" => "max@other.example"})
    assert h1(p) == text("check")
    assert p |> send_form() |> follow() |> h1() == text("needs_review")
    assert %{reason: "domain", party_id: nil} = req(c)

    # a known domain goes on alone
    Mails.drain()
    Mails.mails()
    p = proven(%{@answers | "email" => "max@eu.partner.example", "registration_number" => ""})
    assert p |> send_form() |> to() =~ "/p/v1/sign/"

    # somebody else's company: its number, another domain
    run!(c, "legal_parties.create", %{
      "legal_name" => "Big AG",
      "registration_number" => "HRB 99",
      "address" => "Secret Street 1",
      "website" => "https://big.example"
    })

    Mails.drain()
    Mails.mails()

    p =
      proven(%{
        @answers
        | "registration_number" => "hrb99",
          "website" => "evil.example",
          "email" => "x@evil.example"
      })

    refute p.resp_body =~ "Secret Street"
    p = p |> send_form() |> follow()
    refute p.resp_body =~ "Big AG" or p.resp_body =~ "doubt"

    assert %{reason: "party", party_name: "Big AG", company: %{legal_name: "Example GmbH"}} =
             req(c)
  end

  test "a group type nobody has sent: a member looks, nothing fails", c do
    page!(
      c,
      auto(%{
        "verification" => %{"require_domain_match" => true, "group_type" => "company"},
        "fields" => %{"website" => "off"}
      })
    )

    assert proven() |> send_form() |> follow() |> h1() == text("needs_review")
    assert %{reason: "domain"} = req(c)
  end

  test "declined, voided and expired signatures reach the request; approving sends a voided one again",
       c do
    page!(c, auto())
    p = proven()
    sign = p |> send_form() |> to()
    r = req(c)
    run!(c, "legal_envelopes.void", %{"id" => r.envelope_id, "reason" => "typo"})
    assert %{status: "needs_review", reason: "voided"} = req(c)
    assert [%{"reason" => "voided"}] = events("legal_request.needs_review")
    Mails.drain()
    Mails.mails()
    run!(c, "legal_requests.approve", %{"id" => r.id})
    Mails.drain()
    new = req(c)

    assert new.status == "signing" and new.document_id == r.document_id and
             new.envelope_id != r.envelope_id

    [mail | _] = Mails.mails()
    refute mail.text =~ sign

    # declined by the customer
    new_browser()
    s = mail |> Sign.link() |> verified!()
    s |> Sign.post("decline", reason: "no") |> Sign.follow()
    assert %{status: "rejected", reason: "declined"} = req(c)
    p = go(p.request_path)
    assert h1(p) == text("declined") and p.resp_body =~ @page
    refute p.resp_body =~ "typo"

    # what never led to a signature is erased, with the party it made
    assert Repo.aggregate(Party, :count) == 1
    keys = Repo.all(from(v in DocumentVersion, select: v.pdf_key))
    assert [{:ok, _}] = Enum.map(keys, &Storage.get/1)
    RequestFlow.sweep(DateTime.add(DateTime.utc_now(), 89, :day))
    assert Repo.aggregate(Request, :count) == 1
    RequestFlow.sweep(DateTime.add(DateTime.utc_now(), 91, :day))
    assert Repo.aggregate(Request, :count) == 0

    # the text, the PDF and who was asked to sign too
    for schema <- [Document, DocumentVersion, Envelope, Signer, Event],
        do: assert(Repo.aggregate(schema, :count) == 0, inspect(schema))

    assert [{:error, _}] = Enum.map(keys, &Storage.get/1)
    assert Repo.get(Party, r.party_id) == nil or Repo.get(Party, r.party_id).deleted_at != nil
    assert go(p.request_path).status == 404
  end

  test "signed at an e-signature service: its mail has the link, the status page the file", c do
    store_signature(c)
    page!(c, auto(%{"signing" => %{"countersign" => "auto"}}))
    p = proven()
    sign = p |> send_form() |> to()
    Mails.cap!(%{admin: c.admin, org_id: c.org, project_id: c.p})
    %{id: int} = Repo.get_by!(Integration, name: "cap")
    r = req(c)
    signer = from(s in Signer, where: s.envelope_id == ^r.envelope_id and s.role == "party")
    %{token_hash: hash} = Repo.one!(signer)

    # as `Ket.Legal.Envelopes` stores one of a service: no link of Ket's own
    at = fn provider, hash ->
      Repo.update_all(from(e in Envelope, where: e.id == ^r.envelope_id),
        set: [provider: provider]
      )

      Repo.update_all(signer, set: [token_hash: hash])
    end

    at.(int, nil)
    w = go(p.request_path)

    assert w.resp_body =~
             escaped("signing_service_text", %{
               "service" => "Cap",
               "email" => "erika@example.com"
             })

    refute w.resp_body =~ escaped("signing_button") or w.resp_body =~ "/p/v1/sign/"
    assert to(go(p.request_path <> "/signed.pdf")) == p.request_path

    at.("ket", hash)
    Mails.drain()
    Mails.mails()
    new_browser()
    sign = String.replace_prefix(sign, "https://ket.example.com", "")
    sign |> verified!() |> Sign.post("sign", name: "Erika Muster", consent: "1") |> Sign.follow()
    Mails.drain()
    assert %{status: "signed"} = req(c)
    # signed here: only behind the check of the signature page
    assert to(go(p.request_path <> "/signed.pdf")) == p.request_path

    at.(int, nil)
    done = go(p.request_path)
    [_, file] = Regex.run(~r{href="([^"]+/signed\.pdf)"}, done.resp_body)
    assert file == p.request_path <> "/signed.pdf"
    pdf = go(file)
    assert pdf.status == 200 and String.starts_with?(pdf.resp_body, "%PDF")
    assert [~s(attachment; filename="DPA-) <> _] = get_resp_header(pdf, "content-disposition")
  end

  test "the e-signature service refuses the document: a member hears why and can send it again",
       c do
    page!(c, auto())
    p = proven()
    p |> send_form() |> to()
    r = req(c)
    e = Repo.get!(Envelope, r.envelope_id)

    {:ok, _} =
      Repo.transact_write(fn ->
        {:ok, _} = Envelopes.close(e, ["sent"], "failed", error: "the plan has no API access")
        Documents.move(Repo.get!(Document, r.document_id), ["out_for_signature"], "ready")
      end)

    assert %{status: "needs_review", reason: "failed", error: "the plan has no API access"} =
             req(c)

    assert [%{"reason" => "failed"}] = events("legal_request.needs_review")
    s = go(p.request_path)
    assert h1(s) == text("needs_review")
    refute s.resp_body =~ "API access"

    run!(c, "legal_requests.approve", %{"id" => r.id})
    Mails.drain()
    assert %{status: "signing", error: nil, document_id: same} = req(c)
    assert same == r.document_id
  end

  test "an interrupted or impossible issue: the sweep goes on, a member gets the reason", c do
    page!(c, auto())
    p = proven()
    r = request()
    # the node died after the decision
    set(r.id, status: "approved", updated_at: ago(5, :minute))
    RequestFlow.sweep()
    assert request().status == "approved"
    assert p.request_path |> go() |> h1() == text("approved")
    set(r.id, updated_at: ago(11, :minute))
    RequestFlow.sweep()
    assert %{status: "signing"} = req(c)

    # the company's address is gone since the page was published
    run!(c, "legal_settings.update", %{"signing_authorities" => []})
    Mails.drain()
    Mails.mails()
    p = proven(%{@answers | "email" => "ada@example.com"})
    assert p |> send_form() |> follow() |> h1() == text("needs_review")
    assert %{reason: "failed", error: error} = req(c)
    assert is_binary(error) and error != ""
    p = go(p.request_path)
    refute p.resp_body =~ error
  end

  # --- abuse -------------------------------------------------------------------------------------------------------

  test "limits per address, page and mailbox; spam is stored and answered the same", c do
    rate = %{"ip_per_hour" => 3, "ip_per_day" => 4, "page_per_hour" => 6}
    page!(c, %{"protection" => %{"rate" => rate}})
    ok = ask()
    assert to(ok) =~ "/request/"

    # caught by the trap: the same answer, no mail
    trap = ask(Map.put(@answers, "reply_url", "https://spam.example"))
    assert h1(follow(trap)) == h1(follow(ok)) and same(follow(trap)) == same(follow(ok))
    assert %{status: "spam", reason: "honeypot"} = req(c)
    Mails.drain()
    assert [_] = Mails.mails()

    ask()
    r = ask()

    assert r.status == 429 and h1(r) == text("rate_limited") and
             get_resp_header(r, "retry-after") == ["3600"]

    # nothing is stored for it, another address goes on
    assert Repo.aggregate(Request, :count) == 3
    assert ask(@answers, ip: {198, 51, 100, 1}).status == 303

    # an hour later the day still counts
    Repo.update_all(Request, set: [inserted_at: ago(2, :hour)])
    assert ask().status == 303
    assert ask().status == 429

    # the whole page
    for i <- 2..6, do: ask(@answers, ip: {198, 51, 100, i})
    assert ask(@answers, ip: {198, 51, 100, 9}).status == 429
  end

  # a page without its random parts
  defp same(conn), do: String.replace(conn.resp_body, ~r/nonce(="|-)[A-Za-z0-9+\/]{22}==/, "")

  test "the mailbox: three mails a request, five a day, tries, times, and one address too many",
       c do
    page!(c, %{
      "verification" => %{"email" => "code", "code_attempts" => 2},
      "protection" => %{
        "rate" => %{"address_open" => 1, "ip_per_hour" => 100, "ip_per_day" => 100}
      }
    })

    sent = follow(ask())
    for _ <- 1..4, do: assert(send_form(sent, %{}, 1).resp_body =~ escaped("resent"))
    Mails.drain()
    assert length(Mails.mails()) == 3
    follow(ask())
    follow(ask())
    follow(ask())
    Mails.drain()
    assert length(Mails.mails()) == 2
    assert %{status: "unverified"} = req(c)

    # a member may send one more
    run!(c, "legal_requests.resend_verification", %{"id" => request().id})
    Mails.drain()
    [mail] = Mails.mails()
    r = request()
    page = go("/p/v1/legal/request/" <> Tokens.sign("request", [r.id]))
    code = Mails.code(mail)
    wrong = if code == "000000", do: "111111", else: "000000"
    for _ <- 1..2, do: assert(send_form(page, %{"code" => wrong}).status == 422)
    assert send_form(page, %{"code" => code}).status == 422
    set(r.id, code_attempts: 0, code_expires_at: ago(1, :second))
    assert send_form(page, %{"code" => code}).status == 422
    set(r.id, code_expires_at: DateTime.add(DateTime.utc_now(), 60))
    p = page |> send_form(%{"code" => code}) |> follow() |> send_form() |> follow()
    assert h1(p) == text("needs_review")

    assert {:error, %{code: :conflict}} =
             run(c, "legal_requests.resend_verification", %{"id" => r.id})

    # that mailbox waits for an answer already: the next one is held, and looks the same
    assert ask() |> follow() |> h1() == text("sent")
    assert %{status: "spam", reason: "address_limit"} = req(c)
    assert run!(c, "legal_requests.mark_spam", %{"id" => r.id}).status == "spam"
    assert go(p.request_path).status == 404
  end

  test "links: guessed, of another kind, old, used, after the time; closed and deleted pages",
       c do
    page!(c)
    # a parameter that is no text
    assert go(@page <> "?lang[a]=b").status == 200
    go(@page) |> send_form(@answers) |> to()
    Mails.drain()
    [mail] = Mails.mails()
    link = mail_link(mail, "request")
    r = request()

    for path <- [
          "request/nonsense",
          "status/nonsense",
          "status/" <> Tokens.sign("verify", [r.id]),
          "status/" <> Tokens.sign("status", [r.id]),
          "request/" <> Tokens.sign("status", [r.id]),
          "request/" <> Tokens.sign("verify", [Ket.ID.generate("lrq")])
        ] do
      p = go("/p/v1/legal/" <> path)
      assert p.status == 404, path
      refute p.resp_body =~ "xample"
    end

    set(r.id, code_expires_at: ago(1, :second))
    dead = go(link)
    assert dead.status == 404 and h1(dead) == text("dead_link")
    set(r.id, code_expires_at: DateTime.add(DateTime.utc_now(), 60))
    p = go(link)
    status = p |> send_form() |> to()
    # used: it leads to where the request stands
    assert to(go(link)) == status and to(send_form(p)) == status

    # not sent in time
    set(r.id, expires_at: ago(1, :second))
    RequestFlow.sweep()
    assert %{status: "expired"} = req(c)
    assert status |> go() |> h1() == text("expired")

    old = go(@page)
    run!(c, "legal_request_pages.publish", %{"id" => "dpa"})
    assert send_form(old, @answers).resp_body =~ escaped("err_form")
    run!(c, "legal_request_pages.close", %{"id" => "dpa"})
    assert %{status: 410} = p = go(@page)
    assert h1(p) == text("closed")
    assert send_form(old, @answers).status == 410
    run!(c, "legal_request_pages.delete", %{"id" => "dpa"})
    assert go(@page).status == 404 and go(status).status == 200
    assert %{pages: []} = run!(c, "legal_request_pages.list")
  end

  test "too fast is spam; Cap guards the page and names its server in the policy", c do
    page!(c, %{"protection" => %{"min_fill_s" => 3}})
    assert ask().status == 303
    assert %{status: "spam", reason: "too_fast"} = req(c)

    Mails.cap!(%{admin: c.admin, org_id: c.org, project_id: c.p})

    run!(c, "legal_request_pages.update", %{
      "id" => "dpa",
      "protection" => %{
        "min_fill_s" => 0,
        "captcha" => %{"integration" => "cap", "mode" => "always"},
        "allowed_origins" => ["https://www.acme.example"]
      }
    })

    run!(c, "legal_request_pages.publish", %{"id" => "dpa"})
    p = go(@page)
    [csp] = get_resp_header(p, "content-security-policy")
    assert csp =~ "script-src 'nonce-" and csp =~ "frame-ancestors https://www.acme.example;"
    assert p.resp_body =~ "<cap-widget"
    e = send_form(p, @answers)
    assert e.status == 422 and e.resp_body =~ escaped("err_captcha")
    assert p |> send_form(Map.put(@answers, "cap-token", "good")) |> to() =~ "/request/"
    assert_received {:cap, "/site1/siteverify", %{"response" => "good"}}
  end

  # --- the owner ---------------------------------------------------------------------------------------------------

  test "drafts: defaults, refusals, preview, code, and what stops publishing", c do
    p = run!(c, "legal_request_pages.create", %{"name" => "DPA", "slug" => "dpa"})

    assert %{status: "draft", version: 0, changed: false, documents: [%{"template" => "ket-dpa"}]} =
             p

    assert p.url == "https://ket.example.com" <> @page
    assert go(@page).status == 404

    assert {:error, %{code: :conflict}} = run(c, "legal_request_pages.close", %{"id" => p.id})
    assert {:error, _} = run(c, "legal_request_pages.create", %{"name" => "B", "slug" => "dpa"})

    assert {:error, _} =
             run(c, "legal_request_pages.create", %{"name" => "B", "slug" => "subscribe"})

    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><path d="M0 0h8v8z"/></svg>)

    logo = %{"radius" => 4, "logo_data" => Base.encode64(svg)}

    assert %{theme: %{"radius" => 4, "logo" => "/api/v1/icons/" <> _} = theme} =
             run!(c, "legal_request_pages.update", %{"id" => "dpa", "theme" => logo})

    refute is_map_key(theme, "logo_data")

    for {parts, why} <- [
          {%{"content" => %{"en" => %{"nope" => "x"}}}, "is not a text of the page"},
          {%{"content" => %{"en" => %{"request_link_mail" => "hi"}}},
           "must contain %{verify_url}"},
          {%{"locales" => []}, "at least one locale"},
          {%{"custom_fields" => [%{"key" => "a", "kind" => "select"}]}, "options are needed"},
          {%{"verification" => %{"allowed_domains" => ["gmail.com"]}},
           "anybody can get an address"},
          {%{"signing" => %{"provider" => "default", "countersign" => "auto"}},
           "set signing.provider to ket"}
        ] do
      assert {:error, %{code: :invalid_input, message: m}} =
               run(c, "legal_request_pages.update", Map.put(parts, "id", "dpa"))

      assert m =~ why
    end

    for kind <- RequestHtml.previews() do
      out =
        run!(c, "legal_request_pages.preview", %{
          "id" => "dpa",
          "page" => kind,
          "scheme" => "dark"
        })

      assert out.html =~ "<h1" and out.problems == [], kind
    end

    draft = %{
      "locales" => ["de"],
      "content" => %{"de" => %{"title" => "Vertrag anfordern <x>"}},
      "signing" => %{"countersign" => "auto"},
      "documents" => [
        %{"template" => "ket-dpa", "vars" => ["services"]},
        %{"template" => "ket-terms"}
      ],
      "notify" => ["nope"]
    }

    out = run!(c, "legal_request_pages.preview", %{"id" => "dpa", "draft" => draft})

    assert out.html =~ "Vertrag anfordern &lt;x&gt;" and out.locale == "de" and
             "submit" in out.missing

    # what an own text replaces, for the builder
    assert out.strings["title"] == "Request an agreement" and out.strings["submit"] == "Continue"

    swiss = %{"locales" => ["de-CH"], "content" => %{"de" => %{"title" => "Vertrag anfordern"}}}

    %{strings: strings} =
      run!(c, "legal_request_pages.preview", %{"id" => "dpa", "draft" => swiss})

    assert strings["title"] == "Vertrag anfordern"

    assert ["countersign", "notify_integration", "template", "variable"] =
             out.problems |> Enum.map(& &1.code) |> Enum.uniq() |> Enum.sort()

    run!(c, "legal_request_pages.update", Map.put(draft, "id", "dpa"))

    assert {:error, %{code: :invalid_input, details: %{problems: [_ | _]}}} =
             run(c, "legal_request_pages.publish", %{"id" => "dpa"})

    code = run!(c, "legal_request_pages.embed_code", %{"id" => "dpa"})
    assert ["link", "iframe"] = Enum.map(code.snippets, & &1.kind)
    assert Enum.all?(code.snippets, &(&1.content =~ code.url))

    # a needed answer the page does not ask for would stop every request
    run!(c, "legal_request_pages.create", %{
      "name" => "Two",
      "slug" => "two",
      "fields" => %{"address" => "off"}
    })

    out = run!(c, "legal_request_pages.preview", %{"id" => "two"})
    assert [%{code: "empty_variable", message: m} | _] = out.problems
    assert m =~ "party.address"

    assert %{pages: [%{slug: "dpa"}], next: "" <> _} =
             run!(c, "legal_request_pages.list", %{"limit" => 1})

    assert %{pages: [%{slug: "two"}]} = run!(c, "legal_request_pages.list", %{"q" => "two"})
  end

  test "the variables a template marks public are asked for and checked", c do
    schema = %{
      "type" => "object",
      "properties" => %{
        "seats" => %{"type" => "integer", "minimum" => 1, "description" => "How many people"},
        "plan" => %{"type" => "string", "enum" => ["Team", "Business"], "default" => "Team"},
        "sites" => %{"type" => "array", "items" => %{"type" => "string"}, "default" => []},
        "price" => %{"type" => "string", "default" => "nothing"}
      },
      "required" => ["seats"]
    }

    body = """
    # Order

    {{ party.legal_name }}: {{ vars.seats }} seats, {{ vars.plan }}, {{ vars.price }}{% for s in vars.sites %}, {{ s }}{% endfor %}.

    {% signature "party" %}
    """

    content = %{
      "default_locale" => "en",
      "locales" => %{"en" => %{"title" => "Order", "body" => body}},
      "vars_schema" => schema,
      "filled_by" => %{
        "seats" => "public",
        "plan" => "public",
        "sites" => "public",
        "price" => "owner"
      }
    }

    run!(c, "legal_templates.create", %{"key" => "order", "name" => "Order", "content" => content})

    run!(c, "legal_templates.publish", %{"id" => "order"})
    page!(c, %{"documents" => [%{"template" => "order", "approval" => "auto"}]})
    p = go(@page)
    assert p.resp_body =~ "How many people" and p.resp_body =~ ~s(<option value="Team" selected)
    refute p.resp_body =~ "vars.price"
    given = Map.merge(@answers, %{"vars.seats" => "0", "vars.price" => "less"})
    assert %{status: 422} = e = send_form(p, given)
    assert e.resp_body =~ ~s(href="#f-vars-seats")

    given =
      Map.merge(@answers, %{
        "vars.seats" => "12",
        "vars.sites" => "Bonn\n\nKiel",
        "vars.price" => "less"
      })

    send_form(e, given) |> to()
    Mails.drain()
    [mail] = Mails.mails()
    p = mail |> mail_link("request") |> go() |> send_form() |> follow()
    assert p.resp_body =~ "12 seats, Team, nothing, Bonn, Kiel."
    assert p |> send_form() |> to() =~ "/p/v1/sign/"
    assert req(c).vars == %{"seats" => 12, "plan" => "Team", "sites" => ["Bonn", "Kiel"]}
  end

  test "who may read what", c do
    page!(c)
    proven() |> send_form() |> to()
    r = req(c)
    assert r.email == "erika@example.com" and r.masked == false

    viewer = Repo.insert!(%Ket.Tenancy.Member{email: "v@acme.example", name: "V"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: c.org, member_id: viewer.id, role: "viewer"})
    viewer = %Ket.Actor{kind: :member, id: viewer.id, org_id: c.org}

    with {:ok, seen} <- run_as(c, "legal_requests.get", %{"id" => r.id}, viewer) do
      assert %{email: nil, name: nil, title: nil, custom: nil, vars: nil, masked: true} = seen
      assert seen.company.legal_name == "Example GmbH"
    end

    for op <- ~w(approve reject mark_spam resend_verification),
        do:
          assert(
            {:error, %{code: :forbidden}} =
              run_as(c, "legal_requests." <> op, %{"id" => r.id}, viewer)
          )

    page = run!(c, "legal_request_pages.get", %{"id" => "dpa"})
    assert %{requests: [_], next: nil} = run!(c, "legal_requests.list", %{"page_id" => page.id})
    assert %{pages: [%{requests: %{"needs_review" => 1}}]} = run!(c, "legal_request_pages.list")
  end

  defp run_as(c, op, input, actor), do: Sign.run(c, op, input, actor)

  # --- the recordings ----------------------------------------------------------------------------------------------

  # the last exchange is not one of the browser's
  defp unrecord do
    [{name, [_ | l]} | rest] = Process.get(:flows)
    Process.put(:flows, [{name, l} | rest])
  end

  defp stable(text) do
    css = "priv/static/legal/page.css" |> File.read!() |> String.trim()
    year = Date.utc_today().year

    text
    |> String.replace(css, "{{page.css}}")
    |> String.replace(~r/nonce(="|-)[A-Za-z0-9+\/]{22}==/, "nonce\\1NONCE")
    |> String.replace(~r/\d+\.\d+\.[\w-]{12}\.[\w-]{27}/, "FORM")
    |> String.replace(
      ~r"/p/v1/legal/(request|status|subscription|unsubscribe|objection)/[\w-]{40,}",
      "/p/v1/legal/\\1/TOKEN"
    )
    |> String.replace(~r"/p/v1/sign/[\w-]{48}", "/p/v1/sign/TOKEN")
    |> String.replace(~r/20\d\d-\d\d-\d\d/, "2027-01-15")
    |> String.replace("DPA-#{year}", "DPA-2027")
    |> String.replace(~r/\b[0-9a-f]{64}\b/, String.duplicate("9f86d081884c7d65", 4))
  end

  # a code is another one in every run
  defp field({"code", _}, 422), do: {"code", "111111"}
  defp field({"code", _}, _), do: {"code", "123 456"}
  defp field({k, v}, _), do: {k, stable(v)}

  defp recorded do
    flows =
      for {name, l} <- Enum.reverse(Process.get(:flows)) do
        exchanges =
          for {conn, fields} <- Enum.reverse(l) do
            %{
              method: conn.method,
              path: stable(path(conn)),
              fields: fields && Map.new(fields, &field(&1, conn.status)),
              status: conn.status,
              location:
                conn |> get_resp_header("location") |> List.first() |> then(&(&1 && stable(&1))),
              csp:
                conn
                |> get_resp_header("content-security-policy")
                |> List.first()
                |> then(&(&1 && stable(&1))),
              body: stable(conn.resp_body)
            }
          end

        %{name: name, exchanges: exchanges}
      end

    text = Jason.encode!(flows, pretty: true) <> "\n"
    if System.get_env("KET_WRITE_FIXTURES") == "1", do: File.write!(@recordings, text)

    assert File.exists?(@recordings) and File.read!(@recordings) == text,
           "run this test with KET_WRITE_FIXTURES=1 and commit #{@recordings}"
  end
end

defmodule KetWeb.LegalRequestGroupsTest do
  # The domain of a group proves who works for a company (22 §16.1), read from the analytics store.
  use Ket.AnalyticsCase, backends: [:clickhouse], repo: true

  import Ket.Test.LegalSigningFixture, only: [start: 1, run!: 3]

  alias Ket.{Groups, Repo}
  alias Ket.Legal.{Request, RequestFlow, RequestPages, Tokens}
  alias Ket.QueryFixture, as: F

  @moduletag :tmp_dir
  @moduletag :capture_log
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  test "its own domain only; the new party is linked to the group", %{fx: fx} = ctx do
    c = start(ctx.tmp_dir)
    boot = Application.get_env(:ket, :boot, [])
    url = "http://ket:ket@#{@host}:18123/#{fx.db}"
    Application.put_env(:ket, :boot, Keyword.put(boot, :ch_url, url))

    unless Process.whereis(Ket.CH.Read),
      do: start_supervised!({Ch, F.conn() ++ [name: Ket.CH.Read]})

    {:ok, bin} = Ket.ID.decode(c.env, "env")
    {:ok, env} = Ecto.UUID.load(bin)
    {:ok, 0} = Groups.register(c.p, "company")
    F.events(fx, [{"a1", 1, "view", "2026-03-01 10:00:00", env: env, group0: "org_7"}])

    F.group_props(fx, [{0, "org_7", "domain", ~s("example.com"), "string", 1}], env: env)

    run!(c, "legal_settings.update", %{
      "company" => %{
        "legal_name" => "Acme Ltd",
        "address" => "Dublin",
        "privacy_email" => "p@acme.example"
      }
    })

    run!(c, "legal_request_pages.create", %{
      "name" => "DPA",
      "slug" => "dpa",
      "env_id" => c.env,
      "documents" => [%{"template" => "ket-dpa", "approval" => "auto"}],
      "verification" => %{"require_domain_match" => true, "group_type" => "company"},
      "protection" => %{"min_fill_s" => 0}
    })

    run!(c, "legal_request_pages.publish", %{"id" => "dpa"})
    {:ok, p} = RequestPages.get(c.p, "dpa")
    [o] = RequestPages.offers(p, p.published)

    ask = fn email ->
      params = %{
        "form_token" => Tokens.form(p.id, p.version),
        "legal_name" => "Example GmbH",
        "address" => "Berlin",
        "country" => "DE",
        "signatory_name" => "Erika Muster",
        "signatory_title" => "CEO",
        "email" => email
      }

      client = %{ip: "203.0.113.7", user_agent: "Mozilla/5.0", country: nil}
      {:ok, r} = RequestFlow.submit(p, o, params, client, "en")

      Repo.update_all(Request, set: [code_expires_at: DateTime.add(DateTime.utc_now(), 60)])

      {:ok, r} = RequestFlow.by_token("verify", Tokens.sign("verify", [r.id]))
      {:ok, r} = RequestFlow.verify(r)
      {:ok, r} = RequestFlow.confirm(r)
      r
    end

    assert %{status: "needs_review", reason: "domain"} = ask.("max@other.example")
    # somebody below or beside it is not the group
    assert %{status: "needs_review", reason: "domain"} = ask.("max@evil-example.com")
    assert %{status: "signing"} = r = ask.("max@example.com")

    assert %{group_type: "company", group_key: "org_7"} =
             run!(c, "legal_parties.get", %{"id" => r.party_id})
  end
end
