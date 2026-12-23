defmodule Ket.Legal.EnvelopesTest do
  # The built-in e-signature end to end (22 §14, §28, #426): the Ops of the sender, the signers' pages as a browser
  # without JavaScript, mails, the trail, the seal, time. App env and Oban are global: not async. The pages the
  # Playwright suite of apps/web/e2e/sign shows are recorded here (KET_WRITE_FIXTURES=1 writes them).
  use Ket.RepoCase, async: false

  import Ket.Test.LegalSigningFixture
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Audit, Ops, Repo}
  alias Ket.Legal.{Envelope, Envelopes, Event, Render, Sealed, Settings, Signer, SignText, Trail}
  alias Ket.Ops.Legal.EnvelopeView
  alias Ket.Scripts.Bridge.Dispatch
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.DataRequestsFixture, as: Mails

  @moduletag :tmp_dir
  @moduletag :capture_log
  @recordings "../apps/web/e2e/sign/pages.json"

  setup %{tmp_dir: dir} do
    Process.put(:recorded, [])
    {:ok, start(dir)}
  end

  defp sha(bin), do: Render.sha256(bin)

  defp kinds(e),
    do: Repo.all(from(x in Event, where: x.envelope_id == ^e.id, order_by: x.seq, select: x.kind))

  defp signer(e, n), do: Repo.get_by!(Signer, envelope_id: e.id, position: n)

  defp set(schema, id, fields),
    do: {1, _} = Repo.update_all(from(x in schema, where: x.id == ^id), set: fields)

  defp boxes(html),
    do: Regex.scan(~r/<span class="box[^>]*>.*?<\/small><\/span>/s, html) |> List.flatten()

  # keeps a page for the browser suite, its random parts replaced
  defp record(conn, name) do
    Process.put(:recorded, [{name, conn} | Process.get(:recorded)])
    conn
  end

  defp stable(html) do
    css = "priv/static/sign/page.css" |> File.read!() |> String.trim()

    html
    |> String.replace(css, "{{page.css}}")
    |> String.replace(~r/nonce(="|-)[A-Za-z0-9+\/]{22}==/, "nonce\\1NONCE")
    |> String.replace(~r/(sign\.js|woff2)\?v=\w+/, "\\1")
    |> String.replace(~r"/p/v1/sign/[\w-]{48}", "/p/v1/sign/TOKEN")
    |> String.replace(~r/20\d\d-\d\d-\d\d \d\d:\d\d/, "2027-01-15 09:30")
    |> String.replace(~r/20\d\d-\d\d-\d\d/, "2027-01-15")
    |> String.replace(~r/NDA-20\d\d/, "NDA-2027")
    |> String.replace(~r/lgs_[0-9a-z]{26}/, "lgs_01h455vb4pex5vsknk084sn02q")
    |> String.replace(~r/\b[0-9a-f]{64}\b/, String.duplicate("9f86d081884c7d65", 4))
    |> String.replace(~r/\b[0-9a-f]{16}…/, "9f86d081884c7d65…")
  end

  defp recorded do
    pages =
      for {name, conn} <- Enum.reverse(Process.get(:recorded)) do
        [csp] = get_resp_header(conn, "content-security-policy")
        %{name: name, status: conn.status, csp: stable(csp), body: stable(conn.resp_body)}
      end

    text = Jason.encode!(pages, pretty: true) <> "\n"
    if System.get_env("KET_WRITE_FIXTURES") == "1", do: File.write!(@recordings, text)

    assert File.read!(@recordings) == text,
           "run this test with KET_WRITE_FIXTURES=1 and commit #{@recordings}"
  end

  test "a link and a code, then the member: signed PDF, trail, audit log, verification page", c do
    e = sent!(c, nil, %{"message" => "Please sign by Friday."})

    assert %{
             status: "sent",
             signers: [%{status: "notified"}, %{status: "waiting", verification: "member"}]
           } = e

    assert %{status: "out_for_signature"} =
             run!(c, "legal_documents.get", %{"id" => e.document_id}).document

    assert {:error, %{code: :conflict}} =
             run(c, "legal_documents.archive", %{"id" => e.document_id})

    # the link: nothing of the document before the code, and an opened link alone sends no code
    [mail] = Mails.mails()

    assert mail.to == "erika@example.com" and mail.text =~ "Please sign by Friday." and
             mail.text =~ "Acme Ltd"

    path = link(mail)
    p = page(path)
    assert p.status == 200 and p.resp_body =~ "e•••@example.com"
    refute p.resp_body =~ "keep what they learn"

    assert get_resp_header(p, "cache-control") == ["no-store"] and
             get_resp_header(p, "x-robots-tag") == ["noindex"]

    assert page(path <> "/document.pdf").status == 303
    Mails.drain()
    assert Mails.mails() == []
    record(p, "code-ask")

    # wrong codes run out, and with them the right one
    p = p |> post("send_code") |> follow() |> record("code")
    Mails.drain()
    [mail] = Mails.mails()
    right = code(mail)
    wrong = if right == "000000", do: "111111", else: "000000"
    for _ <- 1..4, do: assert(post(p, "code", code: wrong).status == 422)
    p = post(p, "code", code: wrong)
    assert p.resp_body =~ SignText.t("en", "err_code") |> Plug.HTML.html_escape()
    record(p, "code-wrong")
    assert post(p, "code", code: right).resp_body =~ "Too many wrong codes"
    assert %{signers: [%{locked: true} | _]} = get(c, e)

    # a second code half a minute later, and only once
    assert post(p, "send_code").status == 429
    set(Signer, signer(e, 1).id, code_sent_at: DateTime.add(DateTime.utc_now(), -60))
    p = p |> post("send_code") |> follow()
    Mails.drain()
    [mail] = Mails.mails()
    p = p |> post("code", code: " " <> code(mail)) |> follow()
    assert %{signers: [%{status: "verified", locked: false} | _]} = get(c, e)

    # the document with this signer's boxes, its hash and PDF
    v = run!(c, "legal_documents.get", %{"id" => e.document_id}).version
    assert p.resp_body =~ "keep what they learn" and p.resp_body =~ v.sha256
    assert [b1, b2, b3] = boxes(p.resp_body)

    assert b1 =~ ~s(data-fill="signature") and b2 =~ ~s(data-fill="date_signed") and
             not (b3 =~ "data-fill")

    pdf = page(path <> "/document.pdf")
    assert sha(pdf.resp_body) == v.sha256
    record(p, "sign")

    # errors keep what was typed
    bad = post(p, "sign", name: "Erika <Muster>", hand: "ink", kind: "typed")

    assert bad.status == 422 and bad.resp_body =~ "Erika &lt;Muster&gt;" and
             bad.resp_body =~ ~s(value="ink" checked)

    assert bad.resp_body =~ "e-consent"
    record(bad, "sign-errors")
    stale = post(p, "sign", name: "Erika Muster", consent: "1", sha256: String.duplicate("0", 64))
    assert stale.status == 422 and stale.resp_body =~ "changed while you read it"

    ok = post(p, "sign", name: "Erika Muster", hand: "ink", kind: "typed", consent: "1")
    done = follow(ok)
    assert done.resp_body =~ "You signed"
    record(done, "done")
    # twice is once
    assert post(p, "sign", name: "Someone Else", consent: "1") |> follow() |> Map.get(:resp_body) =~
             "You signed"

    assert %{
             status: "in_progress",
             signers: [%{status: "signed", signature_kind: "typed"}, %{status: "notified"}]
           } = get(c, e)

    # the member is mailed the dashboard's address and signs there
    Mails.drain()
    [mail] = Mails.mails()

    assert mail.to == "jo@acme.example" and
             mail.text =~ "/acme/app/prod/compliance/legal?envelope=#{e.id}"

    sign = %{
      "id" => e.id,
      "kind" => "drawn",
      "name" => "Jo Doe",
      "strokes" => strokes(),
      "consent" => true,
      "sha256" => v.sha256
    }

    assert {:error, %{code: :forbidden, message: m}} =
             run(c, "legal_envelopes.countersign", sign, c.admin)

    assert m =~ "signing authority"

    assert {:error,
            %{code: :invalid_input, details: %{errors: %{"consent" => _, "strokes" => _}}}} =
             run(
               c,
               "legal_envelopes.countersign",
               %{sign | "consent" => false, "strokes" => [[[1, 1]]]},
               c.boss
             )

    run!(c, "legal_envelopes.countersign", sign, c.boss)
    assert {:error, %{code: :conflict}} = run(c, "legal_envelopes.countersign", sign, c.boss)
    Mails.drain()

    # completed: everybody has the signed file
    e = get(c, e)
    assert %{status: "completed", sha256: final, completed_at: %DateTime{}} = e
    assert_received {:stamped, stamped}

    assert [
             %{kind: "signature", text: "Erika Muster", hand: 2, note: note},
             %{kind: "date_signed"},
             %{strokes: [_, _]}
           ] = stamped.stamps

    assert note =~ signer(e, 1).id
    assert map_size(stamped.marks) == 2
    mails = Mails.mails()

    assert Enum.sort(Enum.map(mails, & &1.to)) == [
             "a@b.c",
             "erika@example.com",
             "jo@acme.example"
           ]

    %{document: %{status: "signed"}, envelope: %{status: "completed", sha256: ^final, version: 1}} =
      run!(c, "legal_documents.get", %{"id" => e.document_id})

    p = page(path) |> record("complete")
    assert p.resp_body =~ final
    signed = page(path <> "/signed.pdf")
    assert sha(signed.resp_body) == final and signed.resp_body =~ "% stamped"
    assert String.starts_with?(signed.resp_body, pdf.resp_body)
    # stored encrypted
    row = Repo.get!(Envelope, e.id)
    {:ok, stored} = Ket.Storage.get(row.final_key)
    refute stored =~ "%PDF"
    down = run!(c, "legal_envelopes.download", %{"id" => e.id, "inline" => true})
    assert down.sha256 == final and sha(Base.decode64!(down.data)) == final

    # the trail is a chain that ends in the audit log
    assert kinds(e) |> Enum.uniq() ==
             ~w(created sent notified opened code_sent code_failed code_verified viewed_page consented signed completed downloaded)

    assert %{ok: true, broken_at: nil, audit_log: "ok"} =
             run!(c, "legal_envelopes.verify", %{"id" => e.id})

    %{events: events} = run!(c, "legal_envelopes.trail", %{"id" => e.id, "limit" => 100})
    assert %{ip: "203.0.113.7", browser: "Firefox"} = Enum.find(events, &(&1.kind == "consented"))

    assert %{details: %{"step_up" => true, "signature" => "drawn"}, ip: "198.51.100.9"} =
             events |> Enum.filter(&(&1.kind == "signed")) |> List.last()

    completed = Enum.find(events, &(&1.kind == "completed"))
    [entry] = Repo.all(from(a in Audit.Entry, where: a.op == "legal_envelopes.completed"))

    assert entry.changes["final_sha256"] == [nil, final] and
             entry.changes["trail_hash"] == [nil, completed.hash]

    # the webhook names nobody
    q = from(j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch", select: j.args)

    [event] =
      for %{"type" => "legal_document.signed"} = args <- Repo.all(q), do: Jason.encode!(args)

    assert event =~ final
    refute event =~ "Erika"

    # the verification page: the exact file, its hash, and nothing else
    record(page("/p/v1/legal/verify"), "verify")
    yes = upload(signed.resp_body)

    assert yes.status == 200 and yes.resp_body =~ "This is the exact file we issued" and
             yes.resp_body =~ "Signed by everyone"

    refute yes.resp_body =~ "Erika"
    record(yes, "verify-ok")
    assert upload(pdf.resp_body).resp_body =~ "Sent for signature on"
    no = upload(signed.resp_body <> "\n")
    assert no.resp_body =~ "We did not issue this exact file"
    record(no, "verify-no")

    assert page("/p/v1/legal/verify?sha256=" <> String.upcase(final)).resp_body =~
             "exact file we issued"

    assert page("/p/v1/legal/verify?sha256=zz").status == 400

    api = :get |> conn("/api/v1/legal/verify/#{final}") |> Mails.send_conn()
    assert api.status == 200
    assert %{"found" => true, "kind" => "signed", "version" => 1} = Jason.decode!(api.resp_body)
    api = :get |> conn("/api/v1/legal/verify/#{sha("x")}") |> Mails.send_conn()
    assert %{"found" => false, "title" => nil} = Jason.decode!(api.resp_body)
    recorded()
  end

  defp upload(bin) do
    b = "xxBOUNDARYxx"

    body =
      ~s(--#{b}\r\ncontent-disposition: form-data; name="file"; filename="a.pdf"\r\ncontent-type: application/pdf\r\n\r\n) <>
        bin <> "\r\n--#{b}--\r\n"

    :post
    |> conn("/p/v1/legal/verify", body)
    |> put_req_header("content-type", "multipart/form-data; boundary=#{b}")
    |> send_browser()
  end

  test "a changed, removed or cut off trail does not verify, nor does a changed file", c do
    e =
      c
      |> sent!([Map.put(erika(), "verification", "link")], %{
        "body" => "{% signature \"party\" %}"
      })
      |> single(c)

    assert %{ok: true, events: n} = run!(c, "legal_envelopes.verify", %{"id" => e.id})
    row = &from(x in Event, where: x.envelope_id == ^e.id and x.seq == ^&1)
    e_row = Repo.get!(Envelope, e.id)

    for {change, undo, at, why} <- [
          {[browser: "Chrome"], [browser: "Firefox"], 6, "changed"},
          {[details: %{"signature" => "drawn"}], [details: Repo.one!(row.(7)).details], 7,
           "changed"}
        ] do
      Repo.update_all(row.(at), set: change)

      assert %{ok: false, broken_at: ^at, reason: ^why} =
               run!(c, "legal_envelopes.verify", %{"id" => e.id})

      Repo.update_all(row.(at), set: undo)
    end

    # the IP is sealed; another one in its place is found too
    x = Repo.one!(row.(6))
    {:ok, other} = Sealed.seal(%{"ip" => "1.1.1.1", "salt" => "x"}, Trail.aad(e.id))
    Repo.update_all(row.(6), set: Map.to_list(other))
    assert %{broken_at: 6, reason: "client"} = run!(c, "legal_envelopes.verify", %{"id" => e.id})
    Repo.update_all(row.(6), set: [sealed: x.sealed, kid: x.kid])
    assert %{ok: true} = run!(c, "legal_envelopes.verify", %{"id" => e.id})

    {:ok, stored} = Ket.Storage.get(e_row.final_key)
    {:ok, _} = Ket.Storage.put(e_row.final_key, stored <> "x")

    assert %{ok: false, reason: "file", events: ^n} =
             run!(c, "legal_envelopes.verify", %{"id" => e.id})

    {:ok, _} = Ket.Storage.put(e_row.final_key, stored)

    Repo.delete_all(row.(n))

    assert %{ok: false, broken_at: ^n, reason: "end"} =
             run!(c, "legal_envelopes.verify", %{"id" => e.id})

    Repo.delete_all(row.(3))

    assert %{ok: false, broken_at: 3, reason: "missing", events: 2} =
             run!(c, "legal_envelopes.verify", %{"id" => e.id})
  end

  test "a trail rewritten as a whole differs from the audit log", c do
    link = Map.put(erika(), "verification", "link")
    e = c |> sent!([link], %{"body" => "{% signature \"party\" %}"}) |> single(c)
    verify = fn -> run!(c, "legal_envelopes.verify", %{"id" => e.id}) end
    entry = from(a in Audit.Entry, where: a.op == "legal_envelopes.completed")
    assert %{ok: true, audit_log: "ok"} = verify.()

    # an entry the audit log has let go is no sign of a change
    [saved] = Repo.all(entry)
    Repo.delete_all(entry)
    assert %{ok: false, reason: "audit", audit_log: "missing", broken_at: nil} = verify.()
    done = Repo.get!(Envelope, e.id).completed_at
    set(Envelope, e.id, completed_at: DateTime.add(done, -366, :day))
    assert %{ok: true, audit_log: "expired"} = verify.()
    set(Envelope, e.id, completed_at: done)

    Repo.insert!(
      saved
      |> Map.from_struct()
      |> Map.delete(:__meta__)
      |> then(&struct!(Audit.Entry, &1))
    )

    assert %{ok: true, audit_log: "ok"} = verify.()

    # every row and hash made anew, the head too: the chain fits, the audit log does not
    q = from(x in Event, where: x.envelope_id == ^e.id)
    rows = Repo.all(from(x in q, order_by: x.seq))
    Repo.delete_all(q)
    set(Envelope, e.id, trail_seq: 0, trail_hash: nil)

    for x <- rows,
        do:
          Trail.append(
            %Envelope{id: e.id},
            Map.take(x, ~w(kind actor signer_id doc_sha256 details)a)
          )

    assert {:ok, n} = Trail.verify(%Envelope{id: e.id})
    assert n == length(rows)
    assert %{ok: false, reason: "audit", audit_log: "differs"} = verify.()
  end

  test "codes: a right one resets the count, and the signed copy can be unlocked", c do
    e = sent!(c, [erika()], %{"body" => "{% signature \"party\" %}"})
    [mail] = Mails.mails()
    path = link(mail)
    p = verified!(path)
    assert signer(e, 1).codes_sent == 0

    # reloads are one step of the trail, another browser is another
    for _ <- 1..3, do: page(path)
    assert Enum.count(kinds(e), &(&1 == "viewed_page")) == 1

    p |> post("sign", name: "Erika Muster", consent: "1") |> follow()
    Mails.drain()
    Mails.mails()
    assert %{status: "completed"} = get(c, e)

    # out of codes after the end: the copy is mailed again and opens
    set(Signer, signer(e, 1).id, codes_sent: 10, code_sent_at: nil)
    new_browser()
    assert post(page(path), "send_code").resp_body =~ "No more codes"

    assert {:error, %{code: :not_found}} =
             run(c, "legal_envelopes.remind", %{
               "id" => e.id,
               "signer_id" => Ket.ID.generate("lgs")
             })

    assert %{signers: [%{locked: false}]} = run!(c, "legal_envelopes.remind", %{"id" => e.id})
    Mails.drain()
    assert [%{to: "erika@example.com", text: text}] = Mails.mails()
    assert text =~ "everyone has signed"
    assert verified!(path).resp_body =~ "is signed by everyone"
    assert %{ok: true} = run!(c, "legal_envelopes.verify", %{"id" => e.id})
  end

  # the only signer who is asked signs, and it completes
  defp single(e, c) do
    [mail] = Mails.mails()
    p = page(link(mail))
    p |> post("sign", name: "Erika Muster", consent: "1") |> follow()
    Mails.drain()
    Mails.mails()
    e = get(c, e)
    assert e.status == "completed"
    e
  end

  test "access code, everybody at once, and one who declines ends it", c do
    max =
      Map.merge(erika(), %{
        "name" => "Max Muster",
        "email" => "max@example.com",
        "role" => "owner",
        "access_code" => "tulip-7",
        "verification" => "link"
      })

    e = sent!(c, [erika(), max], %{"order" => "parallel"})
    mails = Mails.mails()
    assert Enum.sort(Enum.map(mails, & &1.to)) == ["erika@example.com", "max@example.com"]
    path = link(Enum.find(mails, &(&1.to == "max@example.com")))

    p = page(path)
    refute p.resp_body =~ "keep what they learn"
    # forms of a state that is not reached do nothing
    assert post(p, "access", step: "sign", name: "Max Muster", consent: "1").status == 303
    assert %{signers: [_, %{status: "opened", access_code: true}]} = get(c, e)
    for _ <- 1..10, do: assert(post(p, "access", code: "rose").status == 422)
    assert post(p, "access", code: "tulip-7").resp_body =~ "Too many wrong access codes"
    assert %{signers: [_, %{locked: true}]} = get(c, e)

    # a reminder is the way out
    run!(c, "legal_envelopes.remind", %{"id" => e.id, "signer_id" => signer(e, 2).id})
    Mails.drain()
    assert [%{to: "max@example.com"} = mail] = Mails.mails()
    assert link(mail) == path
    p = p |> post("access", code: " tulip-7 ") |> follow()
    assert p.resp_body =~ "keep what they learn"

    # another browser starts over
    jar = Process.get(:jar)
    new_browser()
    refute page(path).resp_body =~ "keep what they learn"
    Process.put(:jar, jar)

    p = p |> post("decline", reason: "The price is wrong") |> follow()
    assert p.resp_body =~ "You declined to sign"
    e = get(c, e)

    assert %{
             status: "declined",
             signers: [%{status: "notified"}, %{status: "declined", reason: "The price is wrong"}]
           } = e

    assert %{ok: true} = run!(c, "legal_envelopes.verify", %{"id" => e.id})
    Mails.drain()
    # the other signer and the member who sent it hear of it, not of the reason
    mails = Mails.mails()
    assert Enum.sort(Enum.map(mails, & &1.to)) == ["a@b.c", "erika@example.com"]
    refute Enum.any?(mails, &(&1.text =~ "price"))

    # changed and sent again
    assert %{document: %{status: "declined"}} =
             run!(c, "legal_documents.get", %{"id" => e.document_id})

    run!(c, "legal_envelopes.create", %{
      "document_id" => e.document_id,
      "signers" => [erika(), %{"role" => "owner", "member_id" => c.boss.id}]
    })
  end

  test "reminders until their limit, expiry, void and sending again", c do
    e = sent!(c, nil, %{"reminder_days" => 2, "reminder_max" => 2, "expiry_days" => 10})
    [mail] = Mails.mails()
    now = DateTime.utc_now()
    day = &DateTime.add(now, &1 * 86_400 + 60, :second)

    counts =
      for d <- 1..9 do
        :ok = Envelopes.sweep(day.(d))
        :ok = Envelopes.sweep(day.(d))
        Mails.drain()
        length(Mails.mails())
      end

    assert counts == [0, 1, 0, 1, 0, 0, 0, 0, 0]
    assert %{signers: [%{reminders: 2} | _]} = get(c, e)

    # out of time: closed for the signer at once, by the sweep for everybody
    p = verified!(link(mail))
    set(Envelope, e.id, expires_at: DateTime.add(now, -1))
    assert page(link(mail)).resp_body =~ "can no longer be signed"

    assert post(p, "sign", name: "Erika Muster", consent: "1") |> follow() |> Map.get(:resp_body) =~
             "can no longer be signed"

    :ok = Envelopes.sweep()
    assert %{status: "expired", signers: [%{status: "verified"} | _]} = get(c, e)

    assert %{document: %{status: "ready"}} =
             run!(c, "legal_documents.get", %{"id" => e.document_id})

    Mails.drain()
    assert [%{to: "a@b.c"}] = Mails.mails()

    # again, and withdrawn
    draft = %{
      "document_id" => e.document_id,
      "signers" => [erika(), %{"role" => "owner", "member_id" => c.boss.id}]
    }

    e2 = run!(c, "legal_envelopes.create", draft)
    assert {:error, %{code: :conflict, message: m}} = run(c, "legal_envelopes.create", draft)
    assert m =~ "open envelope"

    e2 =
      run!(c, "legal_envelopes.update", %{"id" => e2.id, "order" => "parallel", "message" => "Hi"})

    assert %{order: "parallel", message: "Hi", signers: [%{name: "Erika Muster"}, _]} = e2
    run!(c, "legal_envelopes.send", %{"id" => e2.id})

    assert {:error, %{code: :conflict}} =
             run(c, "legal_envelopes.update", %{"id" => e2.id, "order" => "parallel"})

    Mails.drain()
    mail = Enum.find(Mails.mails(), &(&1.to == "erika@example.com"))
    e2 = run!(c, "legal_envelopes.void", %{"id" => e2.id, "reason" => "Wrong price"})
    assert %{status: "voided", void_reason: "Wrong price"} = e2
    assert {:error, %{code: :conflict}} = run(c, "legal_envelopes.void", %{"id" => e2.id})
    Mails.drain()
    assert "erika@example.com" in Enum.map(Mails.mails(), & &1.to)
    new_browser()
    refute page(link(mail)).resp_body =~ "Wrong price"

    # closed ones go after the retention, with everything their signers gave
    :ok = Envelopes.sweep(DateTime.add(now, 366, :day))
    assert %{envelopes: []} = run!(c, "legal_envelopes.list")
    assert Repo.aggregate(Signer, :count) == 0 and Repo.aggregate(Event, :count) == 0
  end

  test "a member's stored signature: by hand, by itself, and withdrawn", c do
    auto = %{"role" => "owner", "member_id" => c.boss.id, "auto" => true}
    d = document!(c)

    create = %{
      "document_id" => d.id,
      "signers" => [auto, Map.put(erika(), "verification", "link")]
    }

    assert {:error, %{message: m}} = run(c, "legal_envelopes.create", create)
    assert m =~ "has not allowed automatic signing"

    sig = %{
      "kind" => "drawn",
      "name" => "Jo Doe",
      "strokes" => strokes(),
      "auto_countersign" => true
    }

    assert {:error, %{code: :forbidden}} = run(c, "legal_settings.set_signature", sig, c.admin)
    s = run!(c, "legal_settings.set_signature", sig, c.boss)
    assert s.stored_signatures == [%{member_id: c.boss.id, kind: "drawn", auto_countersign: true}]
    refute inspect(Repo.all(Audit.Entry), limit: :infinity) =~ "320"

    # who signs without being asked comes last, whatever the order given
    e = run!(c, "legal_envelopes.create", create)
    assert [%{role: "party"}, %{auto: true, position: 2}] = e.signers
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    Mails.drain()
    e = single(e, c)
    assert [_, %{status: "signed", signature_kind: "drawn", auto: true}] = e.signers
    %{events: events} = run!(c, "legal_envelopes.trail", %{"id" => e.id})

    assert %{details: %{"auto" => true}, ip: nil} =
             events |> Enum.filter(&(&1.kind == "signed")) |> List.last()

    # withdrawn after it was sent: the member is asked, and signs with it by hand
    d = document!(c)
    e = run!(c, "legal_envelopes.create", %{create | "document_id" => d.id})
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    run!(c, "legal_settings.set_signature", %{sig | "auto_countersign" => false}, c.boss)
    Mails.drain()
    new_browser()
    [mail] = Mails.mails()
    link(mail) |> page() |> post("sign", name: "Erika Muster", consent: "1") |> follow()
    Mails.drain()
    assert ["jo@acme.example"] = Enum.map(Mails.mails(), & &1.to)
    assert %{status: "in_progress", signers: [_, %{status: "notified", auto: false}]} = get(c, e)
    stored = %{"id" => e.id, "kind" => "stored", "consent" => true}
    run!(c, "legal_envelopes.countersign", stored, c.boss)
    Mails.drain()
    assert %{status: "completed"} = get(c, e)

    run!(c, "legal_settings.delete_signature", %{"member_id" => c.boss.id})
    assert %{stored_signatures: []} = run!(c, "legal_settings.get")
  end

  test "nobody signs for a member who is disabled or left", c do
    sig = %{"kind" => "typed", "name" => "Jo Doe", "auto_countersign" => true}
    run!(c, "legal_settings.set_signature", sig, c.boss)
    auto = %{"role" => "owner", "member_id" => c.boss.id, "auto" => true}
    signers = [Map.put(erika(), "verification", "link"), auto]
    q = from(m in Membership, where: m.member_id == ^c.boss.id)

    disable = fn at -> set(Member, c.boss.id, disabled_at: at) end
    leave = fn -> Repo.delete_all(q) end
    join = fn -> Repo.insert!(%Membership{org_id: c.org, member_id: c.boss.id, role: "admin"}) end

    for {go, back} <- [
          {fn -> disable.(DateTime.utc_now()) end, fn -> disable.(nil) end},
          {leave, join}
        ] do
      new_browser()
      e = sent!(c, signers)
      [mail] = Mails.mails()
      go.()
      mail |> link() |> page() |> post("sign", name: "Erika Muster", consent: "1") |> follow()
      Mails.drain()

      # not signed, not asked; whoever prepared it hears of it, once
      assert %{status: "in_progress", error: why, signers: [_, %{status: "waiting", auto: true}]} =
               get(c, e)

      assert why =~ c.boss.id and why =~ "may no longer sign"
      assert [%{to: "a@b.c", text: text}] = Mails.mails()
      assert text =~ "did not sign for Jo Doe"
      later = DateTime.add(DateTime.utc_now(), 2, :hour)
      :ok = Envelopes.sweep(later)
      Mails.drain()
      assert Mails.mails() == []

      # nor in a new envelope
      create = %{"document_id" => document!(c).id, "signers" => signers}

      assert {:error, %{code: :invalid_input, message: m}} =
               run(c, "legal_envelopes.create", create)

      assert m =~ "not a signing authority"

      back.()
      :ok = Envelopes.sweep(later)
      Mails.drain()
      assert %{status: "completed", error: nil} = get(c, e)
      Mails.mails()
    end
  end

  test "an uploaded PDF: boxes per signer, a text to fill in, a copy for a third person", c do
    party = run!(c, "legal_parties.create", %{"legal_name" => "Example GmbH"})

    d =
      run!(c, "legal_documents.create_from_pdf", %{
        "pdf" => Base.encode64("%PDF-1.4\nhello\n%%EOF"),
        "title" => "Order form",
        "party_id" => party.id
      })

    erika = Map.put(erika(), "verification", "link")
    copy = %{"role" => "cc", "name" => "Books", "email" => "books@acme.example"}
    base = %{"document_id" => d.id, "signers" => [copy, erika]}

    box = %{
      "signer" => 1,
      "kind" => "signature",
      "page" => 2,
      "x" => 50,
      "y" => 60,
      "w" => 200,
      "h" => 40
    }

    for {fields, why} <- [
          {[%{box | "page" => 3}], "no page 3"},
          {[%{box | "x" => 500}], "does not fit"},
          {[%{box | "signer" => 2}], "no signer 2"},
          {[%{box | "kind" => "text"}], "needs a label"}
        ] do
      assert {:error, %{code: :invalid_input, message: m}} =
               run(c, "legal_envelopes.create", Map.put(base, "fields", fields))

      assert m =~ why
    end

    # sending asks for a signature box of everybody
    e = run!(c, "legal_envelopes.create", base)
    assert {:error, %{message: m}} = run(c, "legal_envelopes.send", %{"id" => e.id})
    assert m =~ "Erika Muster has no signature field"
    text = %{box | "kind" => "text", "y" => 200} |> Map.put("label", "Order number")
    initials = %{box | "kind" => "initials", "y" => 300}
    run!(c, "legal_envelopes.update", %{"id" => e.id, "fields" => [box, text, initials]})
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    Mails.drain()
    # the copy goes out at the end
    assert [%{to: "erika@example.com"} = mail] = Mails.mails()
    p = mail |> link() |> page()

    assert p.resp_body =~ "<iframe" and p.resp_body =~ "Order number" and
             p.resp_body =~ ~s(name="initials" value="EM")

    record(p, "upload")
    bad = post(p, "sign", name: "Erika Muster", initials: "EM", consent: "1")
    assert bad.status == 422 and bad.resp_body =~ "Order number is missing."

    p
    |> post("sign", [
      {"name", "Erika Muster"},
      {"initials", "E"},
      {"consent", "1"},
      {"fields[f2]", "PO-17"}
    ])
    |> follow()

    Mails.drain()
    assert_received {:stamped, %{stamps: [%{kind: "signature"}, %{text: "PO-17"}, %{text: "E"}]}}
    mails = Mails.mails()
    assert "books@acme.example" in Enum.map(mails, & &1.to)

    # the copy's link shows the signed file after a code of its own mailbox
    new_browser()

    path =
      Enum.find(mails, &(&1.to == "books@acme.example")).text
      |> then(&Regex.run(~r{/p/v1/sign/[\w-]+}, &1))

    if path, do: assert(page(hd(path)).status == 200)
  end

  test "what cannot be sent says why", c do
    d = document!(c)
    owner = %{"role" => "owner", "member_id" => c.boss.id}

    try = fn signers, extra ->
      run(
        c,
        "legal_envelopes.create",
        Map.merge(%{"document_id" => d.id, "signers" => signers}, extra)
      )
    end

    for {signers, extra, why} <- [
          {[%{"role" => "cc", "name" => "A B", "email" => "a@b.co"}], %{}, "at least one signer"},
          {[%{"name" => "Erika", "email" => "nope"}], %{}, "not an email address"},
          {[%{"role" => "owner", "member_id" => c.admin.id}], %{}, "not a signing authority"},
          {[Map.put(owner, "access_code", "12345")], %{}, "for signers by email"},
          {[%{"name" => "漢字", "email" => "a@b.co"}], %{}, "KET_RENDER_FONTS_DIR"},
          {[erika()],
           %{
             "fields" => [
               %{
                 "signer" => 1,
                 "kind" => "signature",
                 "page" => 1,
                 "x" => 1,
                 "y" => 1,
                 "w" => 50,
                 "h" => 20
               }
             ]
           }, "uploaded PDF"}
        ] do
      assert {:error, %{code: :invalid_input, message: m}} = try.(signers, extra)
      assert m =~ why
    end

    # a box of the document without its signer
    {:ok, e} = try.([erika()], %{})
    assert {:error, %{message: m}} = run(c, "legal_envelopes.send", %{"id" => e.id})
    assert m =~ "no signer with it"

    # nothing that sends mail
    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.delete(boot, :smtp_url))
    run!(c, "legal_envelopes.update", %{"id" => e.id, "signers" => [erika(), owner]})
    assert {:error, %{message: m}} = run(c, "legal_envelopes.send", %{"id" => e.id})
    assert m =~ "KET_SMTP_URL"
    Application.put_env(:ket, :boot, boot)

    # a new version meanwhile is what goes out
    run!(c, "legal_documents.render", %{"id" => d.id})
    assert %{version: 2} = run!(c, "legal_envelopes.send", %{"id" => e.id})
  end

  test "settings: ranges, defaults, authorities", c do
    assert %{signing: %{"expiry_days" => 30, "verification" => "link_and_code"}, seal: nil} =
             run!(c, "legal_settings.get")

    assert %{signing: %{"expiry_days" => 7}} =
             run!(c, "legal_settings.update", %{
               "signing" => %{"expiry_days" => 7, "contact" => "legal@acme.example"}
             })

    assert %{signing: %{"expiry_days" => 30, "contact" => "legal@acme.example"}} =
             run!(c, "legal_settings.update", %{"signing" => %{"expiry_days" => nil}})

    assert {:error, _} = run(c, "legal_settings.update", %{"signing" => %{"expiry_days" => 999}})
    assert {:error, _} = run(c, "legal_settings.update", %{"signing" => %{"accent" => "red;}"}})

    assert {:error, %{message: m}} =
             run(c, "legal_settings.update", %{"signing_authorities" => [Ket.ID.generate("mem")]})

    assert m =~ "not an enabled member"
    assert Settings.signing(%Settings{})["max_signers"] == 10
  end

  test "signing is for people: agents, MCP clients, keys and scripts are refused", c do
    e = sent!(c)
    Mails.mails()
    sign = %{"id" => e.id, "kind" => "typed", "name" => "Jo Doe", "consent" => true}
    sig = %{"kind" => "typed", "name" => "Jo Doe"}

    models = [
      %{c.boss | kind: :agent, on_behalf_of: c.boss.id},
      %{c.boss | kind: :mcp, on_behalf_of: c.boss.id},
      %{c.boss | via: :mcp, key_id: Ket.ID.generate("key")}
    ]

    for a <- models,
        {op, in_} <- [
          {"legal_envelopes.countersign", sign},
          {"legal_settings.set_signature", sig},
          {"legal_settings.set_seal", %{}},
          {"legal_envelopes.request", %{"document_id" => e.document_id, "signers" => [erika()]}},
          {"legal.verify_hash", %{"sha256" => sha("x")}}
        ] do
      assert {:error, %{code: :forbidden}} =
               Ops.run(
                 op,
                 a,
                 if(op == "legal.verify_hash", do: in_, else: Map.put(in_, "project_id", c.p))
               )
    end

    # a member's own API key is not the member at the dashboard
    pat = %{c.boss | key_id: Ket.ID.generate("key"), via: :rest}

    assert {:error, %{code: :forbidden, message: m}} =
             run(c, "legal_envelopes.countersign", sign, pat)

    assert m =~ "only a member signed in"
    assert {:error, %{code: :forbidden}} = run(c, "legal_settings.set_signature", sig, pat)

    # a model may prepare, but not know a signer's access code; sending waits for a member
    mcp = Enum.at(models, 1)
    d = document!(c)
    in_ = %{"document_id" => d.id, "signers" => [Map.put(erika(), "access_code", "12345")]}
    assert {:error, %{code: :confirmation_required}} = run(c, "legal_envelopes.create", in_, mcp)

    assert {:error, %{code: :input_required}} =
             EnvelopeView.no_model_codes(mcp, %{signers: [%{access_code: "12345"}]})

    for op <- ~w(legal_envelopes.send legal_envelopes.void),
        do: assert({:ok, %{confirm: :always}} = Ops.fetch(op))

    # without pii:read nobody is named
    reader = %{c.admin | scopes: ["legal:read"]}

    assert %{masked: true, signers: [%{name: nil, email: nil} | _]} =
             run!(c, "legal_envelopes.get", %{"id" => e.id}, reader)

    refute inspect(run!(c, "legal_envelopes.trail", %{"id" => e.id}, reader)) =~ "203.0.113"
    assert {:error, %{code: :forbidden}} = run(c, "legal_envelopes.create", in_, reader)
  end

  test "scripts send only documents of a template a member approved", c do
    d = document!(c)

    call = %{
      env_id: c.env,
      project_id: c.p,
      org_id: c.org,
      scv_id: Ket.ID.generate("scv"),
      capabilities: ["legal:write"]
    }

    send = fn ->
      Dispatch.run_op("legal_envelopes.request", call, %{
        "document_id" => d.id,
        "signers" => [erika(), %{"role" => "owner", "member_id" => c.boss.id}]
      })
    end

    assert {:error, %{code: :forbidden, message: m}} = send.()
    assert m =~ "script_send: true"
    key = %Actor{kind: :service_account, id: "svc", org_id: c.org}

    assert {:error, _} =
             run(c, "legal_templates.update", %{"id" => "nda", "script_send" => true}, key)

    assert %{script_send: true, has_draft: false} =
             run!(c, "legal_templates.update", %{"id" => "nda", "script_send" => true})

    # also one nobody may edit
    assert %{script_send: true} =
             run!(c, "legal_templates.update", %{"id" => "ket-dpa", "script_send" => true})

    assert {:ok, %{status: "sent"} = e} = send.()
    Mails.drain()
    assert [%{to: "erika@example.com"}] = Mails.mails()
    assert get(c, e).signers |> length() == 2
  end

  describe "seal" do
    test "a generated key seals the signed PDF; OpenSSL verifies it and finds a change", c do
      s = run!(c, "legal_settings.set_seal", %{"years" => 2})
      assert %{"subject" => "Acme Ltd", "self_signed" => true, "not_after" => _} = s.seal
      row = Repo.get_by!(Settings, project_id: c.p)
      refute inspect(Map.from_struct(row), limit: :infinity) =~ "PRIVATE KEY"
      assert {:ok, pdf} = sealed_pdf(c)
      assert openssl(pdf, c.tmp_dir) =~ "Verification successful"
      assert openssl(String.replace(pdf, "% stamped", "% Stamped"), c.tmp_dir) =~ "ailure"
      assert %{seal: nil} = run!(c, "legal_settings.delete_seal")
    end

    test "your own P12, RSA or EC, and what is wrong with one", c do
      for {alg, n} <-
            Enum.with_index([
              ~w(-newkey rsa:2048),
              ~w(-newkey ec -pkeyopt ec_paramgen_curve:prime256v1)
            ]) do
        p12 = p12(c.tmp_dir, "k#{n}", alg)

        assert {:error, %{message: m}} =
                 run(c, "legal_settings.set_seal", %{"p12" => p12, "password" => "nope"})

        assert m =~ "password"
        s = run!(c, "legal_settings.set_seal", %{"p12" => p12, "password" => "pässword"})
        assert s.seal["subject"] == "Acme Seal"
        assert {:ok, pdf} = sealed_pdf(c)
        assert openssl(pdf, c.tmp_dir) =~ "Verification successful"
      end

      assert {:error, %{code: :invalid_input}} =
               run(c, "legal_settings.set_seal", %{
                 "p12" => Base.encode64("hello"),
                 "password" => ""
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "legal_settings.set_seal", %{"password" => "x"})
    end

    test "no key service, no seal key in the database", c do
      vault = Application.get_env(:ket, Ket.Vault)
      Application.delete_env(:ket, Ket.Vault)
      result = run(c, "legal_settings.set_seal", %{})
      Application.put_env(:ket, Ket.Vault, vault)
      assert {:error, %{code: :conflict, message: m}} = result
      assert m =~ "KET_ENCRYPTION_KEYS"
    end
  end

  defp sealed_pdf(c) do
    new_browser()

    e =
      sent!(c, [
        Map.put(erika(), "verification", "link"),
        Map.merge(erika(), %{
          "role" => "owner",
          "email" => "o@example.com",
          "verification" => "link"
        })
      ])

    for _ <- 1..2 do
      [mail] = Mails.mails()
      mail |> link() |> page() |> post("sign", name: "Erika Muster", consent: "1") |> follow()
      Mails.drain()
    end

    Mails.mails()
    e |> then(&Repo.get!(Envelope, &1.id)) |> Envelopes.final_pdf()
  end

  defp p12(dir, name, alg) do
    path = &Path.join(dir, "#{name}.#{&1}")

    cert =
      ~w(req -x509 -nodes -days 30 -keyout #{path.("key")} -out #{path.("crt")} -subj) ++
        ["/CN=Acme Seal"]

    {_, 0} = System.cmd("openssl", cert ++ alg, stderr_to_stdout: true)

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(pkcs12 -export -inkey #{path.("key")} -in #{path.("crt")} -out #{path.("p12")} -passout) ++
          ["pass:pässword"],
        stderr_to_stdout: true
      )

    Base.encode64(File.read!(path.("p12")))
  end

  # the detached signature between /Contents < > over everything else (ISO 32000-2 12.8.1)
  defp openssl(pdf, dir) do
    [{at, n}] = Regex.run(~r/(?<=\/Contents <)[0-9a-f]+(?=>)/, pdf, return: :index)
    sig = pdf |> binary_part(at, n) |> Base.decode16!(case: :lower)

    data =
      binary_part(pdf, 0, at - 1) <> binary_part(pdf, at + n + 1, byte_size(pdf) - at - n - 1)

    {out, _} = openssl(sig, data, dir)
    out
  end

  test "every language has every text with the same places" do
    en = "priv/legal/signing/en.json" |> File.read!() |> Jason.decode!()

    places = fn s ->
      ~r/\{\w+\}/ |> Regex.scan(s) |> List.flatten() |> Enum.uniq() |> Enum.sort()
    end

    for l <- SignText.locales() do
      other = "priv/legal/signing/#{l}.json" |> File.read!() |> Jason.decode!()
      assert Map.keys(other) == Map.keys(en)
      for {k, v} <- en, do: assert(places.(other[k]) == places.(v), "#{l} #{k}")
    end
  end
end
