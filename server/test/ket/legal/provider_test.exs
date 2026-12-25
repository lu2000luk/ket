defmodule Ket.Legal.ProviderTest do
  # E-signature vendors (22 §15, #427) against `Ket.Test.FakeESign`: every kind sends the document with the
  # boxes of its signature tags, follows its webhooks (a forged one is refused), voids, reminds, and stores the
  # final PDF with its hash. App env, Oban and the storage root are global: not async.
  use Ket.RepoCase, async: false

  import Ket.Test.LegalSigningFixture
  import Plug.Test

  alias Ket.Integrations
  alias Ket.Integrations.{ESign, Integration, Obs}
  alias Ket.Legal.{Envelope, Envelopes, Event, Provider, Render, Sealed, Signer, Trail}
  alias Ket.Repo
  alias Ket.Scripts.Bridge.Dispatch
  alias Ket.Test.DataRequestsFixture, as: Mails
  alias Ket.Test.FakeESign
  alias Ket.Webhooks.Incoming

  @moduletag :tmp_dir
  @moduletag :capture_log

  @key "a-key-of-the-vendor-1234"
  @kinds ~w(docusign dropbox_sign documenso opensign)

  setup_all do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = key
    %{pem: pem, public_key: {:RSAPublicKey, n, e}}
  end

  setup %{tmp_dir: dir} = t do
    fake = FakeESign.start(key: @key, public_key: t.public_key)
    Application.put_env(:ket, ESign, FakeESign.config(fake))

    on_exit(fn ->
      Application.delete_env(:ket, ESign)
      FakeESign.stop(fake)
    end)

    c = start(dir)
    Cachex.clear(Obs.cache())

    {:ok,
     Map.merge(c, %{fake: fake, target: %{org_id: c.org, project_id: c.project, env_id: nil}})}
  end

  # --- helpers ----------------------------------------------------------------------------------------------

  defp settings("docusign", t),
    do:
      {%{
         "environment" => "demo",
         "integration_key" => "integration-key",
         "user_id" => "user-guid"
       }, %{"private_key" => t.pem, "hmac_key" => @key}}

  defp settings("dropbox_sign", _),
    do: {%{"client_id" => "client-1", "test_mode" => true}, %{"api_key" => @key}}

  defp settings("documenso", _), do: {%{}, %{"api_token" => @key}}
  defp settings("opensign", _), do: {%{}, %{"api_token" => @key, "webhook_key" => @key}}

  defp install!(c, kind, more \\ {%{}, %{}}) do
    {config, creds} = settings(kind, c)
    attrs = %{kind: kind, name: "sign-#{kind}", config: Map.merge(config, elem(more, 0))}
    creds = Map.merge(creds, elem(more, 1))
    {:ok, i, _} = Integrations.create(c.target, Map.put(attrs, :credentials, creds), "test")
    i
  end

  # what a vendor signs with: the endpoint's secret
  defp secret(i), do: Repo.get!(Incoming, i.whk_id).secret

  defp hook(c, i, ext, key) do
    {headers, body} = FakeESign.callback(i.kind, ext, key)
    conn = Mails.send_conn(conn(:post, "/i/v1/hooks/#{i.whk_id}", body), headers: headers)
    drain(c)
    conn
  end

  defp drain(_c \\ nil) do
    Oban.drain_queue(queue: :integrations)
    Oban.drain_queue(queue: :default, with_recursion: true)
  end

  defp sent_at!(c, i, attrs \\ %{}) do
    second = %{"name" => "Sam Jones", "email" => "Sam@example.com"}
    copy = %{"role" => "cc", "name" => "Books", "email" => "books@acme.example"}
    owner = Map.put(second, "role", "owner")

    attrs = Map.merge(%{"signers" => [erika(), owner, copy]}, attrs)
    attrs = if i, do: Map.put(attrs, "provider", i.name), else: attrs

    d = document!(c)
    e = run!(c, "legal_envelopes.create", Map.put(attrs, "document_id", d.id))
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    drain()
    Repo.get!(Envelope, e.id)
  end

  defp signers(e),
    do: Repo.all(from(s in Signer, where: s.envelope_id == ^e.id, order_by: s.position))

  defp kinds(e),
    do: Repo.all(from(x in Event, where: x.envelope_id == ^e.id, order_by: x.seq, select: x.kind))

  # `[{kind, page, x, y, w, h}]` of Erika's boxes as this vendor got them, in points from the top left
  defp boxes("docusign", %{request: r}) do
    tabs = hd(r["recipients"]["signers"])["tabs"]

    for {tab, [t]} <- tabs do
      kind = %{"signHereTabs" => :signature, "dateSignedTabs" => :date}[tab]
      # without DocuSign's own correction
      {kind, String.to_integer(t["pageNumber"]), String.to_integer(t["xPosition"]) - 1,
       String.to_integer(t["yPosition"]) + 7}
    end
  end

  defp boxes("dropbox_sign", %{request: r}) do
    scale = 612 / 595.28

    for %{"signer" => 0} = f <- Jason.decode!(r["form_fields_per_document"]) do
      assert f["width"] == round(180 * scale * 80 / 72)
      kind = %{"signature" => :signature, "date_signed" => :date}[f["type"]]
      {kind, f["page"], round(f["x"] / scale), round(f["y"] / scale)}
    end
  end

  defp boxes("documenso", %{request: r}) do
    for f <- hd(r["recipients"])["fields"] do
      assert_in_delta f["width"], 180 / 595.28 * 100, 0.01
      kind = %{"SIGNATURE" => :signature, "DATE" => :date}[f["type"]]
      {kind, f["page"], round(f["positionX"] * 5.9528), round(f["positionY"] * 8.4189)}
    end
  end

  defp boxes("opensign", %{request: r}) do
    for w <- hd(r["signers"])["widgets"] do
      assert {180, 42} = {w["w"], w["h"]}
      {%{"signature" => :signature, "date" => :date}[w["type"]], w["page"], w["x"], w["y"]}
    end
  end

  # the tags of the fixture's body; the renderer counts from the bottom left corner
  defp expected(e) do
    for %{"signer" => s, "kind" => k} = f <- e.fields, s == hd(signers(e)).id do
      kind = %{"signature" => :signature, "date_signed" => :date}[k]
      {kind, f["page"], round(f["x"]), round(841.89 - f["y"] - f["h"])}
    end
  end

  # --- every kind -------------------------------------------------------------------------------------------

  for kind <- @kinds do
    test "#{kind}: test, create with the boxes, webhooks, completion with file and hash", c do
      kind = unquote(kind)
      i = install!(c, kind)
      assert {:ok, %{ok: true}} = Ket.Ops.run("integrations.test", c.admin, test_input(c, i))

      # the default of the project
      run!(c, "legal_settings.update", %{"esign_provider" => i.name})
      e = sent_at!(c, nil)
      assert %{status: "sent", error: nil, provider: provider} = e
      assert provider == i.id
      ext = e.external_id
      theirs = FakeESign.envelope(c.fake, ext)

      # exactly the file on record, with a box where each tag is
      {:ok, _, v} = Envelopes.subject(e)
      assert Render.sha256(theirs.pdf) == v.sha256
      assert Enum.sort(boxes(kind, theirs)) == Enum.sort(expected(e))
      assert length(expected(e)) == 2

      assert [%{status: "notified"}, %{status: "waiting"}, %{status: "copy"}] = signers(e)
      assert Enum.all?(Enum.take(signers(e), 2), & &1.external_id)
      # Ket mails nobody itself
      assert Mails.mails() == []

      FakeESign.act(c.fake, ext, "erika@example.com", :view)
      assert hook(c, i, ext, "not-the-key-of-the-vendor").status == 401
      assert [%{status: "notified"} | _] = signers(e)

      ok = hook(c, i, ext, secret(i))

      if kind == "dropbox_sign",
        do: assert({200, "Hello API Event Received"} = {ok.status, ok.resp_body}),
        else: assert(ok.status == 202)

      assert [%{status: "opened"}, %{status: "waiting"} | _] = signers(e)

      FakeESign.act(c.fake, ext, "erika@example.com", :sign)
      Provider.sync(e.id)
      assert [%{status: "signed", signed_at: %DateTime{}}, %{status: "notified"} | _] = signers(e)
      assert Repo.get!(Envelope, e.id).status == "in_progress"

      FakeESign.act(c.fake, ext, "Sam@example.com", :sign)
      Provider.sync(e.id)
      drain()

      final = FakeESign.final(c.fake, ext)
      done = get(c, e)
      assert done.status == "completed" and done.sha256 == Render.sha256(final)

      # the vendor mailed the signed copy, Ket has no link of its own to mail
      assert {:error, %{code: :conflict, message: m}} =
               run(c, "legal_envelopes.remind", %{"id" => e.id})

      assert m =~ "legal_envelopes.download"
      assert List.last(kinds(e)) == "completed" and "delivered" in kinds(e)

      file = run!(c, "legal_envelopes.download", %{"id" => e.id, "inline" => true})

      assert Base.decode64!(file.data) == final and file.sha256 == Render.sha256(final)
      in_ = %{"id" => e.id, "inline" => true, "file" => "certificate"}

      if kind == "dropbox_sign" do
        assert done.certificate == false
        assert {:error, %{code: :not_found}} = run(c, "legal_envelopes.download", in_)
      else
        assert Base.decode64!(run!(c, "legal_envelopes.download", in_).data) ==
                 FakeESign.certificate(ext)
      end

      assert {:ok, _} = Trail.verify(Repo.get!(Envelope, e.id))
      assert %{"found" => true, "kind" => "signed"} = verified(final)
      # only the sender hears of it from Ket
      assert Enum.map(Mails.mails(), & &1.to) == ["a@b.c"]
    end

    test "#{kind}: void withdraws it there, and what the vendor voided ends here", c do
      i = install!(c, unquote(kind))
      e = sent_at!(c, i)
      run!(c, "legal_envelopes.void", %{"id" => e.id, "reason" => "a typo in clause 3"})
      drain()
      assert FakeESign.envelope(c.fake, e.external_id).status == "voided"
      assert %{status: "voided", error: nil} = Repo.get!(Envelope, e.id)

      # Dropbox Sign forgets what it cancelled
      if i.kind != "dropbox_sign" do
        e = sent_at!(c, i)
        FakeESign.act(c.fake, e.external_id, nil, :void)
        :ok = Provider.sync(e.id)
        assert %{status: "voided", void_reason: "Voided at " <> _} = Repo.get!(Envelope, e.id)
      end
    end

    test "#{kind}: declined, reminded and signed on your page", c do
      i = install!(c, unquote(kind))
      e = sent_at!(c, i)
      [erika | _] = signers(e)
      run!(c, "legal_envelopes.remind", %{"id" => e.id})
      drain()
      assert [who] = FakeESign.envelope(c.fake, e.external_id).reminded
      assert who in ["erika@example.com", 1]

      FakeESign.act(c.fake, e.external_id, "erika@example.com", {:decline, "wrong company"})
      :ok = Provider.sync(e.id)
      assert Repo.get!(Envelope, e.id).status == "declined"

      # OpenSign's API does not say who
      if i.kind != "opensign" do
        assert %{status: "declined"} = s = Repo.get!(Signer, erika.id)
        assert {:ok, %{"reason" => "wrong company"}} = Sealed.open(s)
      end

      on = %{"embedded" => true, "return_url" => "https://app.example.com/signed"}
      e = sent_at!(c, i, on)
      [erika, second | _] = signers(e)
      link = %{"id" => e.id, "signer_id" => erika.id}
      assert %{url: "http" <> _, kind: kind} = run!(c, "legal_envelopes.signing_url", link)
      assert kind == i.kind
      assert {:error, %{code: :conflict}} = run(c, "legal_envelopes.remind", %{"id" => e.id})
      link = %{link | "signer_id" => second.id}
      assert {:error, %{message: m}} = run(c, "legal_envelopes.signing_url", link)
      assert m =~ "only who is asked now"
      assert erika.next_reminder_at == nil
    end
  end

  defp test_input(c, i), do: %{"org_id" => c.org, "project_id" => c.project, "id" => i.id}

  # what anybody can ask
  defp verified(pdf) do
    path = "/api/v1/legal/verify/#{Render.sha256(pdf)}"
    :get |> conn(path) |> Mails.send_conn() |> Mails.json()
  end

  # --- vendor specifics -------------------------------------------------------------------------------------

  test "documenso: an instance without API v2 gets v1", c do
    FakeESign.put(c.fake, :v2, false)
    i = install!(c, "documenso", {%{"api_url" => c.fake.url <> "/documenso/"}, %{}})
    e = sent_at!(c, i)
    assert "v1:" <> _ = e.external_id
    theirs = FakeESign.envelope(c.fake, e.external_id)
    assert length(theirs.request["fields"]) == length(e.fields)
    assert %{"recipientId" => 1, "pageX" => x} = hd(theirs.request["fields"])
    assert_in_delta x, 56 / 5.9528, 0.01

    for email <- ["erika@example.com", "Sam@example.com"],
        do: FakeESign.act(c.fake, e.external_id, email, :sign)

    assert hook(c, i, e.external_id, secret(i)).status == 202
    assert %{status: "completed", certificate_key: nil} = done = Repo.get!(Envelope, e.id)
    assert done.final_sha256 == Render.sha256(FakeESign.final(c.fake, e.external_id))

    e = sent_at!(c, i)
    run!(c, "legal_envelopes.void", %{"id" => e.id})
    drain()
    assert FakeESign.envelope(c.fake, e.external_id).status == "voided"
  end

  test "docusign: consent, a wrong key and a foreign API host say what to do", c do
    {config, creds} = settings("docusign", c)
    inst = %{kind: "docusign", config: config, credentials: creds}
    mod = Ket.Integrations.Kinds.ESign.DocuSign

    assert {:error, m} = mod.account(%{inst | config: %{config | "user_id" => "no-consent"}}, [])
    assert m =~ "https://account-d.docusign.com/oauth/auth?" and m =~ "sign in as that user"

    assert {:error, m} = mod.account(%{inst | credentials: %{"private_key" => "x"}}, [])
    assert m =~ "not an RSA private key"

    FakeESign.put(c.fake, :url, "https://evil.example")
    assert {:error, m} = mod.account(inst, [])
    assert m =~ "not DocuSign's"
  end

  test "docusign: a revoked token is replaced by a new one", c do
    i = install!(c, "docusign")
    assert %{status: "sent", error: nil} = sent_at!(c, i)
    FakeESign.put(c.fake, :token, "a-newer-token")
    assert %{status: "sent", error: nil, external_id: "9" <> _} = sent_at!(c, i)
  end

  test "dropbox_sign: a request with an error is withdrawn there before it is sent again", c do
    i = install!(c, "dropbox_sign")
    e = sent_at!(c, i)
    FakeESign.act(c.fake, e.external_id, "erika@example.com", {:error, "unknown address"})
    assert :ok = Provider.sync(e.id)
    reason = "Dropbox Sign could not send it: unknown address"
    assert %{status: "failed", error: ^reason} = Repo.get!(Envelope, e.id)

    # the reason stays while the vendor refuses to void it, and afterwards
    FakeESign.put(c.fake, :key, "revoked")
    for _ <- 1..2, do: assert({:error, _} = Provider.void(e.id))
    m = Repo.get!(Envelope, e.id).error

    assert [^reason, "Dropbox Sign still has it open, void it there: HTTP 401" <> _] =
             String.split(m, " | ")

    FakeESign.put(c.fake, :key, @key)
    drain()
    assert FakeESign.envelope(c.fake, e.external_id).status == "voided"
    assert %{status: "failed", error: ^reason} = Repo.get!(Envelope, e.id)
  end

  test "a self-hosted vendor may be on a private network, the files it names only on its host",
       c do
    # this machine's own address, when it has a private one
    {:ok, addrs} = :inet.getif()

    ip =
      Enum.find_value(addrs, fn {ip, _, _} ->
        if Ket.Egress.blocked(ip, false) == :private, do: ip
      end)

    inst = %{
      kind: "opensign",
      config: %{"api_url" => "http://10.0.0.1/api"},
      credentials: %{"api_token" => @key}
    }

    # a private address that a vendor names is not opened
    for own <- [inst, %{inst | config: %{}}, nil] do
      assert {:error, m} = ESign.request("GET", "http://10.0.0.2/file", [], install: own)
      assert m =~ "the address of 10.0.0.2 is private" and m =~ "set api_url"
    end

    if ip do
      fake = FakeESign.start(key: @key, public_key: c.public_key, ip: ip)
      on_exit(fn -> FakeESign.stop(fake) end)
      i = install!(c, "opensign", {%{"api_url" => fake.url <> "/opensign"}, %{}})
      e = sent_at!(%{c | fake: fake}, i)
      assert %{status: "sent", error: nil} = e

      for s <- ["erika@example.com", "Sam@example.com"],
          do: FakeESign.act(fake, e.external_id, s, :sign)

      FakeESign.put(fake, :url, "http://10.0.0.2")
      assert {:error, m} = Provider.sync(e.id)
      assert m =~ "the address of 10.0.0.2 is private"

      FakeESign.put(fake, :url, fake.url)
      assert :ok = Provider.sync(e.id)
      assert Repo.get!(Envelope, e.id).status == "completed"
    end
  end

  test "dropbox_sign: a completed request whose file is not ready is fetched later", c do
    i = install!(c, "dropbox_sign")
    e = sent_at!(c, i)

    for s <- ["erika@example.com", "Sam@example.com"],
        do: FakeESign.act(c.fake, e.external_id, s, :sign)

    FakeESign.put(c.fake, :preparing, true)
    assert {:error, _} = Provider.sync(e.id)
    assert %{status: "in_progress", error: m} = Repo.get!(Envelope, e.id)
    assert m =~ "still making the signed PDF"

    # the callback test of its settings page is signed and about nothing
    assert hook(c, i, nil, @key).resp_body == "Hello API Event Received"

    FakeESign.put(c.fake, :preparing, false)
    # the hourly look at every open envelope
    Envelopes.sweep()
    drain()
    assert %{status: "completed", error: nil} = Repo.get!(Envelope, e.id)
  end

  # --- failures ---------------------------------------------------------------------------------------------

  test "a create is repeated only when the vendor made nothing", c do
    i = install!(c, "opensign")
    new = fn -> run!(c, "legal_envelopes.create", new_input(c, i)) end

    # refused: failed with the vendor's words, the document can be sent again, the sender hears of it
    FakeESign.put(c.fake, :fail, {400, %{error: "Please provide a valid file"}})
    e = new.()
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    drain()
    assert %{status: "failed", error: m} = get(c, e)
    assert m =~ "Please provide a valid file"
    assert [%{to: "a@b.c", subject: "Not sent for signature" <> _}] = Mails.mails()
    assert run!(c, "legal_documents.get", %{"id" => e.document_id}).document.status == "ready"

    # busy: tried again
    FakeESign.put(c.fake, :fail, {429, %{error: "slow down"}})
    e = new.()
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    assert {:error, _} = Provider.create(e.id, false)
    assert %{status: "sent", external_id: nil} = Repo.get!(Envelope, e.id)
    assert :ok = Provider.create(e.id, false)
    assert %{status: "sent", external_id: "9" <> _, error: nil} = Repo.get!(Envelope, e.id)
    before = FakeESign.read(c.fake, :creates)
    # a second run changes nothing
    assert :ok = Provider.create(e.id, false)
    assert FakeESign.read(c.fake, :creates) == before

    # an answer that got lost: nobody knows, so a person looks
    FakeESign.put(c.fake, :fail, {502, %{error: "bad gateway"}})
    e = new.()
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    assert :ok = Provider.create(e.id, false)
    assert %{status: "failed", external_id: nil, error: m} = Repo.get!(Envelope, e.id)
    assert m =~ "it is not known whether OpenSign has the document"

    # voided while the vendor made it
    e = new.()
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    void = fn -> run!(c, "legal_envelopes.void", %{"id" => e.id}) end
    FakeESign.put(c.fake, :on_create, void)
    assert :ok = Provider.create(e.id, false)
    FakeESign.put(c.fake, :on_create, nil)
    drain()
    assert %{status: "voided", external_id: ext} = Repo.get!(Envelope, e.id)
    assert FakeESign.envelope(c.fake, ext).status == "voided"

    # the same after Ket stopped between the claim and the answer
    e = new.()
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    Repo.update_all(from(x in Envelope, where: x.id == ^e.id), set: [external_id: "creating"])
    assert get(c, e).external_id == nil
    before = FakeESign.read(c.fake, :creates)
    assert :ok = Provider.create(e.id, false)
    assert FakeESign.read(c.fake, :creates) == before
    assert Repo.get!(Envelope, e.id).status == "failed"
  end

  defp new_input(c, i),
    do: %{
      "document_id" => document!(c).id,
      "provider" => i.id,
      "signers" => [
        erika(),
        %{"role" => "owner", "name" => "Sam Jones", "email" => "sam@example.com"}
      ]
    }

  test "expiry is Ket's: overdue envelopes end after a last look, a silent vendor gets a week",
       c do
    i = install!(c, "documenso")
    e = sent_at!(c, i)
    at = DateTime.add(e.expires_at, 1, :hour)

    FakeESign.put(c.fake, :key, "revoked")
    assert {:error, _} = Provider.sync(e.id, at)
    assert %{status: "sent", error: "HTTP 401" <> _} = Repo.get!(Envelope, e.id)
    FakeESign.put(c.fake, :key, @key)

    # signed at the last minute
    for s <- ["erika@example.com", "Sam@example.com"],
        do: FakeESign.act(c.fake, e.external_id, s, :sign)

    :ok = Provider.sync(e.id, at)
    assert Repo.get!(Envelope, e.id).status == "completed"

    e = sent_at!(c, i)
    :ok = Provider.sync(e.id, at)
    drain()
    assert Repo.get!(Envelope, e.id).status == "expired"
    assert FakeESign.envelope(c.fake, e.external_id).status == "voided"
  end

  # --- what is refused before anything is stored ------------------------------------------------------------

  test "providers and what they cannot do", c do
    [docusign, dropbox, documenso, opensign] = Enum.map(@kinds, &install!(c, &1))
    {:ok, cap, _} = Integrations.create(c.target, other(), "test")

    create = fn i, signers, more ->
      in_ = %{"document_id" => document!(c).id, "provider" => i, "signers" => signers}
      run(c, "legal_envelopes.create", Map.merge(in_, more))
    end

    sam = %{"role" => "owner", "name" => "Sam Jones", "email" => "sam@example.com"}
    pin = &[Map.put(erika(), "access_code", &1), sam]
    boss = %{"role" => "owner", "member_id" => c.boss.id}

    for {i, signers, more, why} <- [
          {"nowhere", [erika(), sam], %{}, ~s(no integration "nowhere")},
          {cap.id, [erika(), sam], %{}, "does not sign documents"},
          {"ket", [erika(), sam], %{"embedded" => true}, "embedded is for"},
          {docusign.id, [erika(), sam], %{"embedded" => true}, "needs a return_url"},
          {docusign.id, [erika(), sam], %{"return_url" => "javascript:alert(1)"},
           "http or https"},
          {documenso.id, pin.("abcd1"), %{}, "Documenso has no access codes"},
          {dropbox.id, pin.("ab-cd"), %{}, "4 to 12 letters and digits"},
          {opensign.id, pin.("abcd1"), %{}, "4 to 12 digits"},
          {opensign.id, [erika(), %{sam | "email" => "ERIKA@example.com"}], %{},
           "tells signers apart by email"},
          {docusign.id, [erika(), Map.put(boss, "auto", true)], %{}, "auto signs only with Ket's"}
        ] do
      assert {:error, %{code: :invalid_input, message: m}} = create.(i, signers, more)
      assert m =~ why
    end

    {:ok, _, _} = Integrations.update(c.target, dropbox.id, %{enabled: false})
    assert {:error, %{message: m}} = create.(dropbox.id, [erika(), sam], %{})
    assert m =~ "is turned off"

    # the code is kept sealed until the vendor has it, and shown to nobody; a member signs there by email
    assert {:ok, e} = create.(opensign.name, [Map.put(erika(), "access_code", "4711"), boss], %{})
    [erika, jo] = signers(e)
    assert {:ok, %{"access_code" => "4711"}} = Sealed.open(erika)
    refute inspect(get(c, e)) =~ "4711"
    assert %{member_id: nil, verification: "provider"} = jo
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    drain()
    [first, second] = c.fake |> FakeESign.envelopes() |> hd() |> get_in([:request, "signers"])
    assert first["access_code"] == "4711" and second["email"] == "jo@acme.example"
    assert first["role"] != second["role"]
    {:ok, data} = Signer |> Repo.get!(erika.id) |> Sealed.open()
    refute Map.has_key?(data, "access_code")

    # nor does it stay when the vendor refuses the envelope
    assert {:ok, e} = create.(opensign.name, [Map.put(erika(), "access_code", "4711"), sam], %{})
    FakeESign.put(c.fake, :fail, {400, %{error: "Please provide a valid file"}})
    run!(c, "legal_envelopes.send", %{"id" => e.id})
    drain()
    assert %{status: "failed", error: "HTTP 400" <> _} = Repo.get!(Envelope, e.id)
    {:ok, data} = e |> signers() |> hd() |> Sealed.open()
    refute Map.has_key?(data, "access_code")

    # another provider checks its signers again
    {:ok, e} = create.(documenso.id, [erika(), sam], %{})
    change = %{"id" => e.id, "provider" => "ket"}
    assert {:error, %{message: m}} = run(c, "legal_envelopes.update", change)
    assert m =~ "send the signers again"

    assert %{provider: "ket"} =
             run!(c, "legal_envelopes.update", Map.put(change, "signers", [erika(), boss]))

    assert {:error, %{message: m}} =
             run(c, "legal_settings.update", %{"esign_provider" => cap.id})

    assert m =~ "does not sign documents"
  end

  defp other,
    do: %{
      kind: "tally",
      name: "forms",
      config: %{},
      credentials: %{"api_key" => "tally-key"}
    }

  test "a changed vendor key reaches the endpoint; a refused callback shows in the health", c do
    i = install!(c, "docusign")
    assert secret(i) == @key
    e = sent_at!(c, i)

    # each envelope brings its own webhook
    notify = FakeESign.envelope(c.fake, e.external_id).request["eventNotification"]
    assert notify["url"] == "https://ket.example.com/i/v1/hooks/#{i.whk_id}"
    assert hook(c, i, e.external_id, "not-the-key-of-the-vendor").status == 401

    {:ok, inst} = Integrations.resolve(c.target, i.id)
    assert {:degraded, m} = ESign.health(inst)
    assert m =~ "set hmac_key"

    assert {:error, %{message: m}} = Integrations.rotate_inbound_secret(c.target, i.id, nil)
    assert m =~ "set the credential hmac_key"

    creds = %{"hmac_key" => "another-key-of-the-vendor"}
    {:ok, _, _} = Integrations.update(c.target, i.id, %{credentials: creds})
    assert secret(Repo.get!(Integration, i.id)) == "another-key-of-the-vendor"
    assert hook(c, i, e.external_id, "another-key-of-the-vendor").status == 202
    {:ok, inst} = Integrations.resolve(c.target, i.id)
    assert :ok = ESign.health(inst)
  end

  test "scripts send through an integration too", c do
    i = install!(c, "documenso")
    d = document!(c)
    run!(c, "legal_templates.update", %{"id" => "nda", "script_send" => true})

    call = %{
      env_id: c.env,
      project_id: c.p,
      org_id: c.org,
      scv_id: Ket.ID.generate("scv"),
      capabilities: ["legal:write"]
    }

    in_ = c |> new_input(i) |> Map.merge(%{"document_id" => d.id, "embedded" => true})
    assert {:ok, %{status: "sent"} = e} = Dispatch.run_op("legal_envelopes.request", call, in_)
    drain()

    assert %{"distributionMethod" => "NONE"} =
             FakeESign.envelope(c.fake, Repo.get!(Envelope, e.id).external_id).request["meta"]
  end
end
