defmodule KetWeb.LegalPagesTest do
  # Generated legal documents end to end (22 §13, #425): what a fixture install says about itself (sub-processors,
  # record of processing, cookies), the owner's corrections, publishing on public pages without JavaScript, and a
  # new integration that becomes a diff, a draft and notices with an objection link to subscribers and DPA parties.
  # Mail goes to a fake SMTP server; PDFs come from a fake renderer. Changes app env and starts Oban: not async.
  use Ket.RepoCase, async: false

  import Ket.Test.DataRequestsFixture,
    only: [start: 1, drain: 0, mails: 0, send_conn: 2]

  import Plug.Conn
  import Plug.Test

  alias Ket.AI.ProviderRow
  alias Ket.Compliance.Consent
  alias Ket.DataRequests.{Limits, Page}
  alias Ket.Events.{EventDefinition, PropertyDefinition}
  alias Ket.Ingest.RateLimit
  alias Ket.{Legal, Ops, Tenancy}

  alias Ket.Legal.{
    Copy,
    DocumentVersion,
    Refresh,
    Request,
    Sealed,
    Subscriber,
    Subscribers,
    Tokens
  }

  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir
  @moduletag :capture_log
  @url "https://ket.example.com/p/v1/legal/acme/app/"
  @recordings "../apps/web/e2e/legal/pages.json"

  defmodule FakeRenderer do
    @moduledoc false
    def legal(input, _opts),
      do: {:ok, %{pdf: "%PDF-1.7\n#{:erlang.phash2(input)}\n%%EOF", pages: 1, fields: []}}
  end

  defmodule BrokenRenderer do
    @moduledoc false
    def legal(_input, _opts), do: raise("the render worker is gone")
  end

  setup %{tmp_dir: dir} do
    c = ConnectorsFixture.tenancy()
    start(dir)
    Application.put_env(:ket, Legal, renderer: FakeRenderer)
    on_exit(fn -> Application.delete_env(:ket, Legal) end)

    run(c, "legal_settings.update", %{
      company: %{
        "legal_name" => "Acme Ltd",
        "address" => "Dublin",
        "email" => "hi@acme.example",
        "privacy_email" => "privacy@acme.example"
      }
    })

    provider(c, "oa", "OpenAI", "https://api.openai.com/v1")
    c
  end

  defp provider(c, slug, name, url),
    do:
      Repo.insert!(%ProviderRow{
        org_id: c.org,
        slug: slug,
        name: name,
        base_url: url,
        api_type: :openai
      })

  defp call(c, op, input, actor \\ nil),
    do: Ops.run(op, actor || c.admin, Map.put(input, :project_id, c.project))

  defp run(c, op, input \\ %{}) do
    assert {:ok, out} = call(c, op, input)
    out
  end

  defp issue(c, template, extra \\ %{}),
    do: run(c, "legal_documents.create", Map.merge(%{template: template, render: true}, extra)).id

  defp publish(c, template, extra \\ %{}) do
    id = issue(c, template)
    {id, run(c, "legal_documents.publish", Map.put(extra, :id, id))}
  end

  defp get(path, headers \\ []),
    do: :get |> conn("/p/v1/legal/" <> path) |> send_conn(headers: headers)

  defp post(path, fields) do
    :post
    |> conn("/p/v1/legal/" <> path, URI.encode_query(fields))
    |> send_conn(headers: [{"content-type", "application/x-www-form-urlencoded"}])
  end

  defp header(conn, name), do: conn |> get_resp_header(name) |> List.first()

  # the path below /p/v1/legal of the first link of `kind` in a mail
  defp link(mail, kind),
    do: Regex.run(~r{/p/v1/legal/(#{kind}/[\w.~-]+)}, mail.text) |> List.last()

  defp dpa(c, name, email) do
    party = %{
      legal_name: name,
      address: "Berlin",
      signatory: %{name: "Max", title: "CEO", email: email}
    }

    p = run(c, "legal_parties.create", party)
    issue(c, "ket-dpa", %{party_id: p.id})
    p
  end

  describe "what the install says about itself" do
    test "the expected sub-processors, record of processing and cookie policy", c do
      # inside the install: no recipient
      provider(c, "local", "Ollama", "http://ollama:11434/v1")
      Repo.insert!(%EventDefinition{project_id: c.project, name: "signup"})

      Repo.insert!(%PropertyDefinition{
        project_id: c.project,
        key: "email",
        type: "string",
        pii: "hash"
      })

      run(c, "legal_settings.update", %{
        legal_bases: %{"analytics" => "consent"},
        cookies: [%{name: "session", purpose: "keeps you signed in", necessary: true}]
      })

      assert %{entries: [e], pending: []} = run(c, "subprocessors.list")

      assert %{
               name: "OpenAI" <> _,
               country: "US",
               transfer: true,
               missing: [],
               source: "generated"
             } = e

      r = run(c, "ropa.get")
      assert Enum.map(r.activities, & &1.key) == ~w(analytics ai privacy accounts)
      by = Map.new(r.activities, &{&1.key, &1})
      assert by["analytics"].data =~ "email (stored as a hash)"
      assert by["analytics"].legal_basis == "consent, Art 6(1)(a)"
      assert by["analytics"].recipients == "none"
      assert by["ai"].recipients == e.name
      assert by["ai"].transfers =~ "(US): "
      assert by["ai"].retention =~ "days"
      assert [%{"country" => "US"}] = r.transfers
      assert r.measures != [] and r.organisation["legal_name"] == "Acme Ltd"

      %{markdown: list} = run(c, "legal_documents.get", %{id: issue(c, "ket-subprocessors")})
      assert list =~ "OpenAI" and list =~ "at least 30 days"

      %{markdown: record} = run(c, "legal_documents.get", %{id: issue(c, "ket-ropa")})
      assert record =~ "Product analytics" and record =~ "stored as a hash"

      %{markdown: cookies} = run(c, "legal_documents.get", %{id: issue(c, "ket-cookie-policy")})
      assert cookies =~ "keeps you signed in" and cookies =~ "sessionStorage"
      # only stored with an option of `init`
      refute cookies =~ "anonymousIdCookie" or cookies =~ "aid"
    end

    test "cookieless mode lists no SDK storage", c do
      {:ok, env} =
        Tenancy.update_environment(Tenancy.get_environment(c.env), %{
          settings: %{"consent" => %{"mode" => "cookieless"}}
        })

      assert Legal.Facts.snapshot(c.org, env)["cookies"] == []
    end

    test "corrections: change, hide, add, give back, remove", c do
      %{entries: [%{key: key, name: name}]} = run(c, "subprocessors.list")

      assert %{entry: %{location: "EU", overridden: ["location"]}} =
               run(c, "subprocessors.update_entry", %{key: key, location: "EU"})

      assert %{entry: %{location: nil, overridden: []}} =
               run(c, "subprocessors.update_entry", %{key: key, location: nil})

      assert %{key: "manual:1" = manual, entry: %{source: "manual", missing: ["location"]}} =
               run(c, "subprocessors.update_entry", %{
                 name: "Hosting GmbH",
                 purpose: "servers",
                 data: "all data"
               })

      run(c, "subprocessors.update_entry", %{key: key, hidden: true})
      %{markdown: md} = run(c, "legal_documents.get", %{id: issue(c, "ket-subprocessors")})
      assert md =~ "Hosting GmbH"
      refute md =~ name

      assert %{entry: nil} = run(c, "subprocessors.update_entry", %{key: manual, remove: true})

      assert {:error, %{code: :invalid_input}} =
               call(c, "subprocessors.update_entry", %{name: "x"})

      assert {:error, _} = call(c, "subprocessors.update_entry", %{key: "nope", location: "EU"})

      # an audit entry says what changed
      assert {:ok, _} = call(c, "ropa.update_manual", %{key: "accounts", retention: "2 years"})

      assert %{key: "manual:1"} =
               run(c, "ropa.update_manual", %{
                 name: "Payroll",
                 purpose: "pay",
                 data_subjects: "staff",
                 data: "salaries"
               })

      r = run(c, "ropa.get")

      assert %{retention: "2 years", overridden: ["retention"]} =
               Enum.find(r.activities, &(&1.key == "accounts"))

      assert %{name: "Payroll", legal_basis: "not recorded"} = List.last(r.activities)

      %{data: csv, filename: "ropa-" <> _} = run(c, "ropa.export", %{format: "csv"})
      csv = Base.decode64!(csv)
      assert csv =~ "Payroll" and csv =~ "2 years"
      assert length(String.split(String.trim(csv), "\r\n")) == length(r.activities) + 1
      assert %{data: "UEsD" <> _} = run(c, "ropa.export")
    end
  end

  describe "public pages" do
    test "a page without JavaScript with every past version, its files and languages", c do
      {id, out} = publish(c, "ket-privacy-policy", %{note: "First <version>"})
      assert out.url == @url <> "privacy"
      assert out.document.status == "published"

      page = get("acme/app/privacy")
      assert page.status == 200 and page.resp_body =~ "<h1>Privacy Policy</h1>"
      refute page.resp_body =~ "<script" or page.resp_body =~ ~r/ on\w+=/
      assert page.resp_body =~ "First &lt;version&gt;"
      csp = header(page, "content-security-policy")
      assert csp =~ "default-src 'none'" and csp =~ "frame-ancestors *"
      assert get("acme/app/privacy", [{"if-none-match", header(page, "etag")}]).status == 304

      # a change is not public until published
      run(c, "legal_documents.update", %{id: id, vars: %{"minimum_age" => 18}})
      run(c, "legal_documents.render", %{id: id})
      assert get("acme/app/privacy.md").resp_body =~ "under 16"
      assert get("acme/app/privacy/v/2").status == 404
      assert {:error, %{code: :conflict}} = call(c, "legal_documents.archive", %{id: id})
      run(c, "legal_documents.publish", %{id: id, note: "Age"})
      assert get("acme/app/privacy.md").resp_body =~ "under 18"

      past = get("acme/app/privacy/v/1")

      assert past.resp_body =~ "under 16" and past.resp_body =~ "earlier version" and
               past.resp_body =~ "noindex"

      assert get("acme/app/privacy/v/1.md").resp_body =~ "under 16"

      json = get("acme/app/privacy.json")
      assert header(json, "access-control-allow-origin") == "*"

      assert %{"version" => 2, "html" => "<h1>" <> _, "subprocessors" => nil} =
               body = Jason.decode!(json.resp_body)

      assert [%{"version" => 2, "note" => "Age"}, %{"version" => 1}] = body["versions"]

      pdf = get("acme/app/privacy.pdf")
      assert header(pdf, "content-type") =~ "application/pdf"

      assert pdf.resp_body ==
               Base.decode64!(run(c, "legal_documents.download", %{id: id, inline: true}).data)

      assert %{url: url, version_url: past, subscribe_url: nil} =
               run(c, "legal_documents.public_url", %{id: id})

      assert url == @url <> "privacy" and past == @url <> "privacy/v/2"

      run(c, "legal_documents.unpublish", %{id: id})

      for p <- ~w(privacy privacy.md privacy.pdf privacy/v/1),
          do: assert(get("acme/app/" <> p).status == 404)

      run(c, "legal_documents.void", %{id: id, reason: "replaced"})

      assert %{document: %{status: "void", void_reason: "replaced"}} =
               run(c, "legal_documents.get", %{id: id})

      assert {:error, %{code: :conflict}} = call(c, "legal_documents.publish", %{id: id})
    end

    test "languages of one page, and what cannot be published", c do
      content = %{
        "default_locale" => "en",
        "locales" => %{
          "en" => %{"title" => "Terms", "body" => "# English"},
          "de" => %{"title" => "AGB", "body" => "# Deutsch"}
        }
      }

      run(c, "legal_templates.create", %{
        key: "agb",
        name: "AGB",
        type: "terms",
        audience: "public",
        content: content
      })

      run(c, "legal_templates.publish", %{id: "agb"})
      en = issue(c, "agb")
      de = issue(c, "agb", %{locale: "de"})
      for id <- [en, de], do: run(c, "legal_documents.publish", %{id: id})

      assert get("acme/app/terms").resp_body =~ "English"
      page = get("acme/app/terms", [{"accept-language", "de-AT,en;q=0.5"}])
      assert page.resp_body =~ "Deutsch" and page.resp_body =~ ~s(<html lang="de")
      assert get("acme/app/terms?lang=en").resp_body =~ "English"

      assert {:error, %{code: :conflict, message: m}} =
               call(c, "legal_documents.publish", %{id: issue(c, "agb")})

      assert m =~ "pass another slug"

      p = dpa(c, "Kunde GmbH", "max@kunde.example")
      %{documents: [d]} = run(c, "legal_documents.list", %{type: "dpa", party_id: p.id})
      assert {:error, %{message: m}} = call(c, "legal_documents.publish", %{id: d.id})
      assert m =~ "agreement with a customer"
      assert get("acme/app/../x").status == 404
      assert get("acme/nope/terms").status == 404
    end

    test "a published privacy policy can ask visitors for consent again", c do
      {id, out} = publish(c, "ket-privacy-policy", %{reprompt: true})
      assert out.banner_env_ids == [c.env]
      banner = Consent.stored(Tenancy.get_environment(c.env).settings)["banner"]

      assert %{
               "policy_version" => "privacy-v1",
               "links" => %{"privacy_policy" => @url <> "privacy"}
             } = banner

      # a change of wording asks nobody
      run(c, "legal_documents.render", %{id: id})
      assert %{banner_env_ids: []} = run(c, "legal_documents.publish", %{id: id})
      assert Consent.stored(Tenancy.get_environment(c.env).settings)["banner"] == banner

      assert {:error, %{code: :invalid_input}} =
               call(c, "legal_documents.publish", %{id: issue(c, "ket-ropa"), reprompt: true})
    end
  end

  describe "sub-processor changes" do
    test "a new integration: diff, draft, notices with an objection link, a decision", c do
      {id, _} = publish(c, "ket-subprocessors")
      party = dpa(c, "Kunde GmbH", "max@kunde.example")
      quiet = dpa(c, "Leise GmbH", "leise@kunde.example")
      run(c, "legal_parties.update", %{id: quiet.id, notices: false})

      # double opt-in
      assert get("acme/app/subprocessors").resp_body =~ "subprocessors/subscribe"
      assert get("acme/app/subprocessors/subscribe").resp_body =~ ~s(type="email")
      assert post("acme/app/subprocessors/subscribe", %{email: "nope"}).status == 422
      assert post("acme/app/subprocessors/subscribe", %{email: "Eva@Example.com"}).status == 200
      drain()
      assert [%{to: "eva@example.com"} = ask] = mails()
      confirm = link(ask, "subscription")
      assert %{status: 200} = get(confirm)
      assert %{subscribers: [%{status: "pending"}]} = run(c, "subprocessor_subscribers.list")
      assert post(confirm, %{}).resp_body =~ "Subscription confirmed"
      # who is subscribed is not told, and nothing is sent again
      assert post("acme/app/subprocessors/subscribe", %{email: "eva@example.com"}).status == 200
      drain()
      assert mails() == []

      assert {:error, %{code: :conflict}} = call(c, "subprocessors.publish_notice", %{})

      # a new provider
      provider(c, "ds", "DeepSeek", "https://api.deepseek.com/v1")
      assert %{pending: [%{change: "added"}]} = run(c, "subprocessors.list")

      assert %{facts_changes: [_ | _], document: %{facts_changed: true}} =
               run(c, "legal_documents.get", %{id: id})

      assert :ok = Refresh.run()
      drain()
      assert [%{to: "a@b.c", text: text}] = mails()
      assert text =~ "DeepSeek" and text =~ "Version 2 is ready"
      # once per change
      assert :ok = Refresh.run()
      drain()
      assert mails() == []

      assert %{document: %{status: "ready", published_version: 1, current_version: 2}} =
               run(c, "legal_documents.get", %{id: id})

      refute get("acme/app/subprocessors.md").resp_body =~ "DeepSeek"

      dry = run(c, "subprocessors.publish_notice", %{dry_run: true})
      assert %{published: false, parties: 1, subscribers: 1, version: 2, changes: [_]} = dry
      refute get("acme/app/subprocessors.md").resp_body =~ "DeepSeek"
      day = Date.add(Date.utc_today(), 30)

      assert %{published: true, effective_at: ^day} =
               run(c, "subprocessors.publish_notice", %{note: "For support."})

      drain()
      sent = Map.new(mails(), &{&1.to, &1})
      assert Enum.sort(Map.keys(sent)) == ["eva@example.com", "max@kunde.example"]

      for {_, m} <- sent,
          do:
            assert(m.text =~ "DeepSeek" and m.text =~ "For support." and m.text =~ to_string(day))

      assert sent["max@kunde.example"].text =~ "Kunde GmbH"
      assert {:error, %{message: m}} = call(c, "subprocessors.publish_notice", %{})
      assert m =~ "was announced"

      page = get("acme/app/subprocessors")
      assert page.resp_body =~ "takes effect on #{day}" and page.resp_body =~ "Added: DeepSeek"

      assert %{"subprocessors" => [_, _]} =
               Jason.decode!(get("acme/app/subprocessors.json").resp_body)

      # the customer objects, once
      objection = link(sent["max@kunde.example"], "objection")
      assert get(objection).resp_body =~ "<textarea"
      assert post(objection, %{text: " "}).status == 422
      assert post(objection, %{text: "Not in China, <b>please</b>", name: "Max"}).status == 200
      assert get(objection).resp_body =~ "Objection received"
      assert post(objection, %{text: "again"}).status == 200

      assert %{requests: [r], next: nil} =
               run(c, "legal_requests.list", %{status: "needs_review"})

      assert %{
               party_id: pid,
               text: "Not in China, <b>please</b>",
               email: "max@kunde.example",
               document_version: 2
             } = r

      assert pid == party.id

      # sealed at rest, masked without pii:read
      refute inspect(Repo.get!(Request, r.id), limit: :infinity) =~ "China"
      reader = %{c.admin | scopes: ["legal:read"]}

      assert {:ok, %{masked: true, text: nil, email: nil}} =
               call(c, "legal_requests.get", %{id: r.id}, reader)

      assert {:ok, %{subscribers: [%{email: nil}]}} =
               call(c, "subprocessor_subscribers.list", %{}, reader)

      assert %{status: "approved"} =
               run(c, "legal_requests.approve", %{id: r.id, answer: "We leave it off for you."})

      drain()
      assert [%{to: "max@kunde.example", text: answer}] = mails()
      assert answer =~ "We leave it off for you."
      assert {:error, %{code: :conflict}} = call(c, "legal_requests.reject", %{id: r.id})
      logged = inspect(Repo.all(Ket.Audit.Entry), limit: :infinity, printable_limit: :infinity)
      refute logged =~ "China" or logged =~ "leave it off" or logged =~ "eva@"

      # a link used after the change took effect is closed
      v = Repo.get_by!(DocumentVersion, document_id: id, version: 2)
      eva = link(sent["eva@example.com"], "objection")
      past = Map.put(v.notice, "effective_at", to_string(Date.utc_today()))
      v |> Ecto.Changeset.change(notice: past) |> Repo.update!()
      assert get(eva).status == 410

      # a mail client's own unsubscribe button posts to the same link
      eva = sent["eva@example.com"]
      assert eva.headers =~ "List-Unsubscribe: <https://ket.example.com/p/v1/legal/unsubscribe/"
      assert eva.headers =~ "List-Unsubscribe-Post: List-Unsubscribe=One-Click"
      refute sent["max@kunde.example"].headers =~ "List-Unsubscribe"

      # unsubscribing forgets the address
      off = link(sent["eva@example.com"], "unsubscribe")
      assert get(off).resp_body =~ "eva@example.com"

      assert %{subscribers: [%{status: "confirmed"} = s]} =
               run(c, "subprocessor_subscribers.list")

      assert post(off, %{}).resp_body =~ "Unsubscribed"
      assert {:ok, %{}} = Sealed.open(Repo.get!(Subscriber, s.id))

      assert %{subscribers: [%{status: "unsubscribed", email: nil}]} =
               run(c, "subprocessor_subscribers.list")

      run(c, "subprocessor_subscribers.remove", %{id: s.id})
      assert Repo.aggregate(Subscriber, :count) == 0
    end

    test "every contact of a customer has an own objection link", c do
      publish(c, "ket-subprocessors")
      p = dpa(c, "Kunde GmbH", "max@kunde.example")
      contacts = [%{email: "legal@kunde.example"}, %{email: "dpo@kunde.example"}]
      run(c, "legal_parties.update", %{id: p.id, contacts: contacts})
      provider(c, "ds", "DeepSeek", "https://api.deepseek.com/v1")
      Refresh.run()
      run(c, "subprocessors.publish_notice")
      drain()

      links =
        for %{text: text} = m <- mails(),
            text =~ "/objection/",
            into: %{},
            do: {m.to, link(m, "objection")}

      assert Enum.sort(Map.keys(links)) == ["dpo@kunde.example", "legal@kunde.example"]

      assert post(links["dpo@kunde.example"], %{text: "No"}).resp_body =~ "Objection received"
      assert get(links["legal@kunde.example"]).resp_body =~ "<textarea"
      assert post(links["legal@kunde.example"], %{text: "Never"}).status == 200

      %{requests: requests} = run(c, "legal_requests.list")

      assert Enum.sort(Enum.map(requests, &{&1.email, &1.text})) == [
               {"dpo@kunde.example", "No"},
               {"legal@kunde.example", "Never"}
             ]

      assert Enum.all?(requests, &(&1.party_id == p.id))
      dpo = Enum.find(requests, &(&1.text == "No"))
      run(c, "legal_requests.reject", %{id: dpo.id, answer: "It stays."})
      drain()
      assert [%{to: "dpo@kunde.example"}] = mails()
    end

    test "a change published without a notice is announced with the next one", c do
      {id, _} = publish(c, "ket-subprocessors")

      next = fn slug, name, url, op ->
        provider(c, slug, name, url)
        run(c, "legal_documents.render", %{id: id})
        run(c, op, if(op =~ "notice", do: %{}, else: %{id: id}))
      end

      next.("ds", "DeepSeek", "https://api.deepseek.com/v1", "legal_documents.publish")

      %{changes: changes} =
        next.("mi", "Mistral", "https://api.mistral.ai/v1", "subprocessors.publish_notice")

      assert [_, _] = changes
      assert inspect(changes) =~ "DeepSeek" and inspect(changes) =~ "Mistral"

      # what was announced is not announced again
      assert %{changes: [one]} =
               next.("co", "Cohere", "https://api.cohere.com/v1", "subprocessors.publish_notice")

      assert inspect(one) =~ "Cohere"
    end

    test "a change of facts waits for a failed render and for mail", c do
      {id, _} = publish(c, "ket-subprocessors")
      provider(c, "ds", "DeepSeek", "https://api.deepseek.com/v1")
      notified = fn -> Repo.get!(Legal.Document, id).facts_notified end

      Application.put_env(:ket, Legal, renderer: BrokenRenderer)
      assert :ok = Refresh.run()
      assert notified.() == nil
      Application.put_env(:ket, Legal, renderer: FakeRenderer)

      boot = Application.get_env(:ket, :boot)
      Application.put_env(:ket, :boot, Keyword.put(boot, :smtp_url, nil))
      assert :ok = Refresh.run()
      assert notified.() =~ ":unmailed"
      drain()
      assert mails() == []
      assert %{document: %{current_version: 2}} = run(c, "legal_documents.get", %{id: id})

      Application.put_env(:ket, :boot, boot)
      assert :ok = Refresh.run()
      assert :ok = Refresh.run()
      drain()
      assert [%{to: "a@b.c", text: text}] = mails()
      assert text =~ "Version 2 is ready"
      assert %{document: %{current_version: 2}} = run(c, "legal_documents.get", %{id: id})
    end

    test "a stranger's address gets few confirmation mails", c do
      publish(c, "ket-subprocessors")
      ask = fn -> post("acme/app/subprocessors/subscribe", %{email: "x@y.example"}).status end

      # as if the last mail was `minutes` ago
      wait = fn minutes ->
        s = Repo.one!(Subscriber)
        back = &DateTime.add(&1, -minutes, :minute)
        set = [sent_at: back.(s.sent_at), asked_at: back.(s.asked_at)]
        s |> Ecto.Changeset.change(set) |> Repo.update!()
      end

      for _ <- 1..5 do
        assert ask.() == 200
        assert ask.() == 200
        wait.(11)
      end

      drain()
      assert length(mails()) == 3
      assert Repo.one!(Subscriber).asks == 3

      # asking on does not keep the row
      week = DateTime.add(DateTime.utc_now(), 7, :day)
      assert ask.() == 200
      assert Subscribers.prune(week) == 1
      assert ask.() == 200

      page = %{"confirmations_per_address" => 1, "confirmation_days" => 1}
      run(c, "legal_settings.update", %{page: page})
      wait.(11)
      ask.()
      drain()
      assert length(mails()) == 1
      assert Subscribers.prune(DateTime.add(DateTime.utc_now(), 1, :day)) == 1

      # the time between two mails and the first day that counts again
      run(c, "legal_settings.update", %{page: %{"confirmation_resend_minutes" => 60}})
      ask.()
      wait.(25 * 60)
      ask.()
      wait.(30)
      ask.()
      drain()
      assert length(mails()) == 2
      assert Repo.one!(Subscriber).asks == 1
    end

    test "unconfirmed addresses go after a week; links are signed per purpose", c do
      publish(c, "ket-subprocessors")
      post("acme/app/subprocessors/subscribe", %{email: "x@y.example"})
      [s] = Repo.all(Subscriber)
      refute inspect(s, limit: :infinity) =~ "x@y"
      assert Subscribers.prune(DateTime.utc_now()) == 0
      assert Subscribers.prune(DateTime.add(DateTime.utc_now(), 8, :day)) == 1

      token = Tokens.sign("confirm", [s.id])
      assert Tokens.open("confirm", token) == {:ok, [s.id]}
      assert Tokens.open("unsubscribe", token) == :error
      assert get("unsubscribe/" <> token).status == 404
      assert get("subscription/x").status == 404
      # a bot fills the hidden field
      post("acme/app/subprocessors/subscribe", %{email: "bot@y.example", website: "x"})
      assert Repo.aggregate(Subscriber, :count) == 0
      assert get("acme/app/privacy/subscribe").status == 404
    end
  end

  # The pages as a browser gets them, for the Playwright suite in apps/web/e2e/legal (KET_WRITE_FIXTURES=1 writes them)
  test "the recorded pages of the browser suite", c do
    content = %{
      "default_locale" => "de",
      "locales" => %{
        "de" => %{
          "title" => "Unterauftragsverarbeiter",
          "body" => "# Unterauftragsverarbeiter\n\nDiese Unternehmen verarbeiten Daten für uns."
        }
      }
    }

    german = %{key: "liste", name: "Liste", type: "subprocessors", audience: "public"}
    run(c, "legal_templates.create", Map.put(german, :content, content))
    run(c, "legal_templates.publish", %{id: "liste"})
    {id, _} = publish(c, "ket-subprocessors")
    run(c, "legal_documents.publish", %{id: issue(c, "liste", %{locale: "de"})})
    dpa(c, "Kunde GmbH", "max@kunde.example")
    provider(c, "ds", "DeepSeek", "https://api.deepseek.com/v1")
    run(c, "legal_documents.render", %{id: id})
    list = "acme/app/subprocessors"
    post(list <> "/subscribe", %{email: "eva@example.com"})
    drain()
    [ask] = mails()
    confirm = get(link(ask, "subscription"))
    post(link(ask, "subscription"), %{})
    input = %{document_id: id, note: "For support answers."}
    run(c, "subprocessors.publish_notice", input)
    drain()
    sent = Map.new(mails(), &{&1.to, link(&1, "objection")})
    objection = sent["max@kunde.example"]

    text =
      [
        {"document", get(list)},
        {"past", get(list <> "/v/1")},
        {"german", get(list <> "?lang=de")},
        {"subscribe", get(list <> "/subscribe")},
        {"subscribe-german", get(list <> "/subscribe?lang=de")},
        {"subscribe-invalid", post(list <> "/subscribe", %{email: "nope"})},
        {"subscribed", post(list <> "/subscribe", %{email: "new@example.com"})},
        {"confirm", confirm},
        {"objection", get(objection)},
        {"objection-empty", post(objection, %{text: " ", name: "Max"})},
        {"objected", post(objection, %{text: "No"})},
        {"dead", get("objection/x")}
      ]
      |> Enum.map(fn {name, conn} -> recorded(name, conn) end)
      |> Jason.encode!(pretty: true)

    if System.get_env("KET_WRITE_FIXTURES") == "1", do: File.write!(@recordings, text)

    assert File.read(@recordings) == {:ok, text},
           "run this test with KET_WRITE_FIXTURES=1 and commit #{@recordings}"
  end

  # nonces and dates differ on every run, the styles are read from their files
  defp recorded(name, conn) do
    stable =
      &(&1
        |> String.replace(~r/nonce(="|-)[A-Za-z0-9+\/]{22}==/, "nonce\\1NONCE")
        |> String.replace(~r/20\d\d-\d\d-\d\d/, "2027-01-15"))

    body =
      conn.resp_body
      |> String.replace(Page.base_css(), "{{dsr.css}}")
      |> String.replace(File.read!("priv/static/legal/page.css"), "{{legal.css}}")

    csp = header(conn, "content-security-policy")
    %{name: name, status: conn.status, csp: stable.(csp), body: stable.(body)}
  end

  test "reading a policy does not use up the data request forms' limit", c do
    publish(c, "ket-privacy-policy")
    boot = Application.get_env(:ket, :boot)
    Application.put_env(:ket, :boot, Keyword.put(boot, :legal_pages_per_second, 3))

    # without the fixture's fresh bucket per call
    status = fn method, path ->
      method
      |> conn("/p/v1/legal/" <> path)
      |> Map.put(:remote_ip, {198, 51, 100, 9})
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init(roles: [:edge, :api]))
      |> Map.fetch!(:status)
    end

    :ets.delete_all_objects(RateLimit.table())
    assert Enum.all?(1..30, fn _ -> status.(:get, "acme/app/privacy.json") == 200 end)
    assert 429 in Enum.map(1..10, fn _ -> status.(:get, "acme/app/privacy.json") end)
    assert Limits.burst("198.51.100.9") == :ok
    # a form still has the strict one
    assert 429 in Enum.map(1..25, fn _ -> status.(:post, "subscription/x") end)
  end

  test "every language has every text with its values", c do
    page = Legal.settings(c.project).page
    assert Copy.text(page, "de-AT", "versions") == "Versionen"
    assert Copy.text(page, "it", "versions") == "Versions"
    assert Enum.sort(Map.keys(Copy.languages())) == ~w(de es fr)

    names = &(~r/%{\w+}/ |> Regex.scan(&1) |> Enum.sort())

    for {language, texts} <- Copy.languages() do
      assert Enum.sort(Map.keys(texts)) == Enum.sort(Copy.keys())

      for {k, v} <- texts do
        assert Copy.problem(k, v) == nil, "#{language} #{k}"
        assert names.(v) == names.(Copy.default()[k]), "#{language} #{k}"
      end
    end
  end

  test "texts of pages and mails: replaced per language, checked for what they must hold", c do
    refused = fn input ->
      assert {:error, %{code: :invalid_input, details: d}} =
               call(c, "legal_settings.update", input)

      inspect(d)
    end

    text = &%{page: %{"texts" => %{"en" => %{"notice_mail" => &1}}}}
    assert refused.(text.("Hello")) =~ "must contain %{changes}"
    assert refused.(text.("%{no_such_name_425}")) =~ "uses %{no_such_name_425}, which it does not"

    m = refused.(%{legal_bases: %{"analitics" => "consent"}})
    assert m =~ "neither a consent purpose nor an activity"

    run(c, "legal_settings.update", %{page: %{"texts" => %{"de" => %{"versions" => "Fassungen"}}}})

    page = Legal.settings(c.project).page
    assert Copy.text(page, "de-AT", "versions") == "Fassungen"
    assert Copy.text(page, "en", "versions") == "Versions"

    # null removes a key, others stay
    run(c, "legal_settings.update", %{page: %{"subscriptions" => false}})
    run(c, "legal_settings.update", %{page: %{"texts" => nil}})
    assert %{"subscriptions" => false} = page = Legal.settings(c.project).page
    refute page["texts"]
    publish(c, "ket-subprocessors")
    refute get("acme/app/subprocessors").resp_body =~ "/subscribe"
    assert get("acme/app/subprocessors/subscribe").status == 404
  end

  test "roles: a project admin prepares, only an org admin publishes", c do
    m = Repo.insert!(%Ket.Tenancy.Member{email: "lead@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: c.org, member_id: m.id, role: "member"})

    Repo.insert!(%Ket.Tenancy.ProjectGrant{
      project_id: c.project,
      member_id: m.id,
      role: "project_admin"
    })

    lead = %Ket.Actor{kind: :member, id: m.id, org_id: c.org}
    id = issue(c, "ket-subprocessors")
    assert {:ok, _} = call(c, "subprocessors.list", %{}, lead)
    assert {:ok, _} = call(c, "ropa.get", %{}, lead)

    for {op, input} <- [
          {"legal_documents.publish", %{id: id}},
          {"legal_documents.void", %{id: id, reason: "x"}},
          {"subprocessors.publish_notice", %{}},
          {"legal_requests.approve", %{id: "lrq_01h455vb4pex5vsknk084sn02q"}}
        ],
        do: assert({:error, %{code: :forbidden}} = call(c, op, input, lead))
  end
end
