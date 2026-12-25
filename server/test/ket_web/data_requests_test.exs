defmodule KetWeb.DataRequestsTest do
  # The public endpoints of data request forms and their Ops (14 §16-§21, roadmap #274): what a form serves, CORS,
  # errors per field, the same answer for everybody, limits, traps, the captcha, documents, a member's replies and
  # retention. No analytics: matching is Ket.DataRequests.RequestsTest's. App env and Oban are global: not async.
  use Ket.RepoCase, async: false

  import Ket.Test.DataRequestsFixture
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Ops, Storage}
  alias Ket.DataRequests.{Forms, Submission, Submissions, Tokens}
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir
  @moduletag :capture_log
  @pdf "%PDF-1.7 an id card"

  setup %{tmp_dir: dir} do
    c = ConnectorsFixture.tenancy()
    start(dir)
    Map.merge(c, %{env_id: c.env, org_id: c.org, project_id: c.project})
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, :env_id, c.env_id))

  defp ask(email \\ "a@example.com"),
    do: %{type: "access", jurisdiction: "gdpr", identity: %{email: email}}

  defp last, do: Repo.one!(from(s in Submission, order_by: [desc: s.id], limit: 1))

  defp verified(c, slug, email \\ "a@example.com") do
    {202, %{"submission" => id}} = submit(slug, ask(email))
    # matching needs an analytics database: the state a member sees
    Repo.update_all(from(s in Submission, where: s.id == ^id),
      set: [status: "needs_review", contact_ok: true, verified_via: ["email"]]
    )

    drain()
    mails()
    {:ok, s} = Submissions.get(c.env_id, id)
    s
  end

  describe "the form" do
    test "serves the published copy in the wanted language with an ETag; 404 and 410", c do
      f =
        form!(c, "privacy", %{
          locales: ["en", "de"],
          content: %{
            de: %{strings: %{title: "Datenschutzanfrage", closed_md: "Schreiben Sie uns."}}
          },
          jurisdictions: %{enabled: ["gdpr", "ccpa"], notes: %{gdpr: %{en: "One month."}}}
        })

      assert f.url == "https://ket.example.com/p/v1/dsr/acme/app/privacy"
      assert "intro_md" in f.missing["de"]

      conn =
        http(:get, "acme/app/privacy.json", nil,
          headers: [{"accept-language", "fr, de-AT;q=0.8, en;q=0.5"}, {"cf-ipcountry", "DE"}]
        )

      assert conn.status == 200
      form = json(conn)
      assert form["locale"] == "de" and form["strings"]["title"] == "Datenschutzanfrage"

      assert form["strings"]["submit"] == "Send request",
             "English fills what the locale leaves out"

      assert %{"options" => [%{"value" => "gdpr", "note_md" => "One month."}, _]} =
               form["jurisdictions"]

      assert Enum.find(form["request_types"], &(&1["type"] == "opt_out_sale"))["email"] == "off"
      refute conn.resp_body =~ "routing" or conn.resp_body =~ "ip_per_hour"

      [etag] = get_resp_header(conn, "etag")

      again =
        http(:get, "acme/app/privacy.json", nil,
          headers: [{"accept-language", "de"}, {"if-none-match", etag}]
        )

      assert again.status == 304 and get_resp_header(again, "ket-form-token") != []
      assert json(http(:get, "acme/app/privacy.json?lang=en"))["locale"] == "en"

      # an edit is not public before the publish
      assert {:ok, %{unpublished_changes: true}} =
               op(c, "dsr_forms.update", %{id: "privacy", locales: ["en"]})

      assert json(http(:get, "acme/app/privacy.json?lang=de"))["locale"] == "de"

      assert http(:get, "acme/app/other.json").status == 404
      assert http(:post, "acme/app/other/submit", %{}).status == 404
      assert {:ok, %{status: "closed"}} = op(c, "dsr_forms.close", %{id: f.id})
      conn = http(:get, "acme/app/privacy.json?lang=de")
      assert conn.status == 410 and json(conn)["title"] == "Schreiben Sie uns."
      assert http(:post, "acme/app/privacy/submit", %{form_token: "x"}).status == 410
    end

    test "answers the allowed origins only", c do
      form!(c, "privacy", %{protection: %{allowed_origins: ["https://shop.example"]}})
      ok = http(:get, "acme/app/privacy.json", nil, headers: [{"origin", "https://shop.example"}])
      assert get_resp_header(ok, "access-control-allow-origin") == ["https://shop.example"]
      assert [exposed] = get_resp_header(ok, "access-control-expose-headers")
      assert exposed =~ "ket-form-token"

      pre =
        http(:options, "acme/app/privacy/submit", nil,
          headers: [{"origin", "https://shop.example"}]
        )

      assert pre.status == 204 and get_resp_header(pre, "access-control-allow-methods") != []

      for m <- [:options, :post],
          do:
            assert(
              http(m, "acme/app/privacy/submit", nil,
                headers: [{"origin", "https://evil.example"}]
              ).status == 403
            )
    end

    test "publishing needs an email channel; a draft and its preview say so", c do
      boot = Application.get_env(:ket, :boot)
      Application.put_env(:ket, :boot, Keyword.delete(boot, :smtp_url))
      {:ok, f} = op(c, "dsr_forms.create", %{name: "P", slug: "p"})
      assert %{status: "draft", version: 0, problems: [%{code: "no_email_channel"}]} = f

      assert {:error, %{code: :invalid_input, message: m}} =
               op(c, "dsr_forms.publish", %{id: f.id})

      assert m =~ "KET_SMTP_URL"

      assert {:ok, %{definition: %{locale: "en"}, emails: emails, problems: [_]}} =
               op(c, "dsr_forms.preview", %{id: f.id})

      assert %{text: text} = Enum.find(emails, &(&1.kind == "verify"))
      assert text =~ "/p/v1/dsr/verify/"

      Application.put_env(:ket, :boot, boot)
      assert {:ok, %{version: 1, status: "published"}} = op(c, "dsr_forms.publish", %{id: f.id})

      assert {:error, %{code: :invalid_input}} =
               op(c, "dsr_forms.update", %{
                 id: "p",
                 content: %{en: %{emails: %{verify: %{body: "{% if %}"}}}}
               })

      assert {:error, _} = op(c, "dsr_forms.create", %{name: "Q", slug: "p"})

      assert {:ok, %{slug: "q", status: "draft"}} =
               op(c, "dsr_forms.duplicate", %{id: "p", name: "Q", slug: "q"})

      assert {:ok, %{forms: [%{slug: "p"}, %{slug: "q"}]}} = op(c, "dsr_forms.list", %{})
      assert {:ok, %{deleted: true}} = op(c, "dsr_forms.delete", %{id: "p"})
      assert http(:get, "acme/app/p.json").status == 404
      assert {:ok, _} = op(c, "dsr_forms.create", %{name: "P", slug: "p"})
    end
  end

  describe "a submission" do
    test "gets errors per field, and never its values back", c do
      form!(c, "privacy", %{
        fields: [
          %{key: "email", kind: "email", required: true},
          %{key: "reason", kind: "select", options: [%{value: "a"}], types: ["access"]},
          %{key: "born", kind: "date", types: ["access"]}
        ]
      })

      for {change, field, code} <- [
            {%{type: "nope"}, "type", "invalid_option"},
            {%{jurisdiction: "mars"}, "jurisdiction", "invalid_option"},
            {%{type: "opt_out_sale"}, "jurisdiction", "invalid_option"},
            {%{identity: %{}}, "email", "required"},
            {%{identity: %{email: "not an address"}}, "email", "invalid_email"},
            {%{answers: %{reason: "b"}}, "reason", "invalid_option"},
            {%{answers: %{born: "1/2/1990"}}, "born", "invalid_date"}
          ] do
        assert {400, body} = submit("privacy", Map.merge(ask(), change))
        assert body["details"]["fields"] == %{field => code}
        refute inspect(body) =~ "not an address"
      end

      assert {400, %{"details" => %{"reason" => "form_token"}}} =
               submit("privacy", Map.put(ask(), :form_token, "1.x"))

      assert Repo.aggregate(Submission, :count) == 0
    end

    test "a stale form token is answered with one that keeps the time the form was open", c do
      form!(c, "slow", %{protection: %{min_fill_s: 60}})
      {:ok, f} = Forms.get(c.env_id, "slow")

      again = fn token ->
        assert {400, %{"details" => %{"reason" => "form_token", "form_token" => new}}} =
                 submit("slow", Map.put(ask(), :form_token, token))

        assert {202, _} = submit("slow", Map.put(ask(), :form_token, new))
        last().reason
      end

      # a day old; published again meanwhile
      assert again.(Tokens.form(f, 90_000)) == nil
      assert again.(Tokens.form(%{f | version: f.version - 1}, 61)) == nil
      # filled too fast stays too fast, and an invented token earns no time
      assert again.(Tokens.form(%{f | version: f.version - 1}, 2)) == "filled too fast"
      assert again.("1.1.x") == "filled too fast"
      assert Tokens.form_age(f, Tokens.form(f, -5)) == :error
    end

    test "answers the same over the person's limit, to the honeypot and to a robot's speed", c do
      form!(c, "privacy", %{
        protection: %{rate: %{subject_open: 1, ip_per_hour: 100, ip_per_day: 100}}
      })

      form!(c, "slow", %{
        protection: %{min_fill_s: 60, rate: %{ip_per_hour: 100, ip_per_day: 100}}
      })

      shape = fn {status, body} -> {status, Map.delete(body, "submission"), Map.keys(body)} end

      first = submit("privacy", ask())
      assert last().status == "unverified"

      # an address anybody can type blocks nobody: only confirmed submissions count
      submit("privacy", ask())
      assert last().status == "unverified"
      drain()
      token = link(Enum.find(mails(), &(&1.text =~ "/verify/")), "verify")
      assert {:ok, _} = Submissions.verify(token)
      again = submit("privacy", ask("A@example.com"))
      assert %{status: "spam", reason: "subject limit"} = last()
      honey = submit("privacy", Map.put(ask("b@example.com"), :website, "x"))
      assert %{status: "spam", reason: "honeypot"} = last()
      slow = submit("slow", ask("c@example.com"))
      assert %{status: "spam", reason: "filled too fast"} = last()

      assert Enum.map([again, honey, slow], shape) == List.duplicate(shape.(first), 3)

      Repo.update_all(from(s in Submission, where: s.status == "verified"),
        set: [status: "needs_review"]
      )

      drain()
      assert mails() == []

      # an address that is not Ket's to know: confirming or repeating a spam row answers alike too
      for {202, %{"submission" => id}} <- [first, honey] do
        assert http(:post, "acme/app/privacy/resend", %{submission: id}).status == 202

        assert http(:post, "acme/app/privacy/verify", %{submission: id, code: "123456"}).status ==
                 400
      end
    end

    test "is limited per address, per form and by email", c do
      form!(c, "privacy", %{
        protection: %{
          rate: %{ip_per_hour: 2, ip_per_day: 3, form_per_hour: 4, emails_per_submission: 2}
        }
      })

      assert {202, %{"submission" => id}} = submit("privacy", ask("1@example.com"))
      assert {202, _} = submit("privacy", ask("2@example.com"))
      assert {429, _} = submit("privacy", ask("3@example.com"))

      conn =
        http(
          :post,
          "acme/app/privacy/submit",
          Map.put(ask("3@example.com"), :form_token, token("privacy"))
        )

      assert [_] = get_resp_header(conn, "retry-after")

      for n <- 1..2,
          do: assert({202, _} = submit("privacy", ask("x#{n}@example.com"), ip: {203, 0, 113, 8}))

      assert {429, _} = submit("privacy", ask("y@example.com"), ip: {203, 0, 113, 9})

      for _ <- 1..3, do: http(:post, "acme/app/privacy/resend", %{submission: id})
      drain()
      assert length(Enum.filter(mails(), &(&1.to == "1@example.com"))) == 2

      # no raw address is stored
      refute inspect(Repo.query!("SELECT * FROM dsr_submissions").rows) =~ "203.0.113"
    end

    test "counts an IPv6 client per /64", c do
      form!(c, "privacy", %{protection: %{rate: %{ip_per_hour: 1}}})
      ip = &{0x2001, 0xDB8, 0, &1, 0, 0, 0, &2}
      assert {202, _} = submit("privacy", ask("1@example.com"), ip: ip.(1, 1))
      assert {429, _} = submit("privacy", ask("2@example.com"), ip: ip.(1, 2))
      assert {202, _} = submit("privacy", ask("3@example.com"), ip: ip.(2, 1))
    end

    test "can be confirmed after its form closed", c do
      f = form!(c, "privacy", %{verification: %{email: "code"}})
      {202, %{"submission" => id}} = submit("privacy", ask())
      drain()
      mails()
      assert {:ok, _} = op(c, "dsr_forms.close", %{id: f.id})
      assert http(:post, "acme/app/privacy/resend", %{submission: id}).status == 202
      drain()
      [m] = mails()
      body = %{submission: id, code: code(m)}
      assert http(:post, "acme/app/privacy/verify", body).status == 200
      assert last().status == "verified"
      assert http(:post, "acme/app/privacy/submit", %{}).status == 410
    end

    test "answers 400 to uploads without a field and ignores a locale that is no text", c do
      form!(c, "privacy")
      path = Path.join(c.tmp_dir, "up")
      File.write!(path, @pdf)
      upload = %Plug.Upload{path: path, filename: "me.pdf", content_type: "application/pdf"}

      for files <- [upload, [upload], "text"] do
        params = %{"form_token" => token("privacy"), "files" => files}

        conn =
          :post
          |> conn("/p/v1/dsr/acme/app/privacy/submit", params)
          |> put_req_header("content-type", "multipart/form-data")
          |> send_conn()

        assert conn.status == 400 and conn.resp_body =~ "files[<field key>]"
      end

      assert {202, _} = submit("privacy", Map.put(ask(), :locale, 5))
      assert last().locale == "en"
    end

    test "passes the captcha before anything is stored", c do
      cap!(c)
      form!(c, "privacy", %{protection: %{captcha: %{integration: "cap", mode: "always"}}})

      assert %{"captcha" => %{"mode" => "always", "endpoint" => "http://127.0.0.1" <> _}} =
               json(http(:get, "acme/app/privacy.json"))

      assert {403, %{"details" => %{"reason" => "captcha_required"}}} = submit("privacy", ask())

      assert {403, %{"details" => %{"reason" => "captcha_failed"}}} =
               submit("privacy", Map.put(ask(), :captcha_token, "bad"))

      assert_received {:cap, "/site1/siteverify",
                       %{"secret" => "cap-secret", "response" => "bad"}}

      assert Repo.aggregate(Submission, :count) == 0
      assert {202, _} = submit("privacy", Map.put(ask(), :captcha_token, "good"))
      assert last().client["captcha"] == "passed"

      # suspicious: only an automated client, or an address near its limit
      form!(c, "sus", %{
        protection: %{captcha: %{integration: "cap"}, rate: %{ip_per_hour: 100, ip_per_day: 100}}
      })

      browser = [
        headers: [
          {"user-agent",
           "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0"}
        ]
      ]

      assert {202, _} = submit("sus", ask("s@example.com"), browser)

      assert {403, _} =
               submit("sus", ask("t@example.com"),
                 headers: [{"user-agent", "Mozilla/5.0 HeadlessChrome/140.0.0.0 Safari/537.36"}]
               )

      # a server that does not answer refuses, it does not wave through
      stop_supervised!(:cap)
      assert {503, _} = submit("privacy", Map.put(ask("z@example.com"), :captcha_token, "good"))

      assert {:error, %{code: :invalid_input}} =
               with(
                 {:ok, f} <-
                   op(c, "dsr_forms.create", %{
                     name: "N",
                     slug: "n",
                     protection: %{captcha: %{integration: "gone", mode: "always"}}
                   }),
                 do: op(c, "dsr_forms.publish", %{id: f.id})
               )
    end

    test "takes documents of the accepted types, sealed, deleted on a rejection", c do
      form!(c, "privacy", %{
        fields: [
          %{key: "email", kind: "email", required: true},
          %{key: "proof", kind: "file", required: true}
        ],
        verification: %{manual: true},
        protection: %{max_files: 1}
      })

      send_files = fn files ->
        params = %{
          "type" => "access",
          "jurisdiction" => "gdpr",
          "identity" => %{"email" => "a@example.com"},
          "form_token" => token("privacy"),
          "files" => files
        }

        :post
        |> conn("/p/v1/dsr/acme/app/privacy/submit", params)
        |> put_req_header("content-type", "multipart/form-data")
        |> send_conn()
      end

      upload = fn body ->
        path = Path.join(c.tmp_dir, "up-#{System.unique_integer([:positive])}")
        File.write!(path, body)
        %Plug.Upload{path: path, filename: "me.pdf", content_type: "application/pdf"}
      end

      assert json(send_files.(%{}))["details"]["fields"] == %{"proof" => "required"}

      assert json(send_files.(%{"proof" => upload.("<html>")}))["details"]["fields"] == %{
               "proof" => "file_type"
             }

      assert json(send_files.(%{"proof" => [upload.(@pdf), upload.(@pdf)]}))["details"]["fields"] ==
               %{"proof" => "file_count"}

      assert send_files.(%{"proof" => upload.(@pdf)}).status == 202

      s = last()
      assert [%{"key" => key, "type" => "application/pdf", "field" => "proof"}] = s.files
      assert {:ok, @pdf} = Storage.get(key)
      refute File.read!(Path.join(c.tmp_dir, key)) =~ "id card"
      refute inspect(s.files) =~ "me.pdf"

      assert {:ok, %{documents: [%{"url" => "http" <> _}]}} =
               op(c, "dsr_submissions.get", %{id: s.id})

      assert {:ok, %{status: "rejected", files: 0}} =
               op(c, "dsr_submissions.reject", %{id: s.id, reason: "Not you."})

      assert {:error, _} = Storage.get(key)
      drain()
      assert %{text: text} = Enum.find(mails(), &(&1.subject =~ "declined"))
      assert text =~ "Not you."
    end
  end

  describe "members" do
    test "ask for more and get the answer on the status page", c do
      form!(c, "privacy")
      s = verified(c, "privacy")

      assert {:ok, %{waiting_for_reply: true}} =
               op(c, "dsr_submissions.request_info", %{id: s.id, message: "Which account?"})

      drain()
      assert [%{text: text} = m] = mails()
      assert text =~ "Which account?"
      refute inspect(Repo.all(from(j in Oban.Job, select: j.args))) =~ "Which account"

      path = "status/" <> link(m, "status")

      assert %{"state" => "needs_info", "message" => "Which account?"} =
               json(http(:get, path <> ".json"))

      assert http(:post, path <> "/reply", %{text: " "}).status == 400
      assert %{"state" => "in_review"} = json(http(:post, path <> "/reply", %{text: "The first"}))
      assert http(:post, path <> "/reply", %{text: "again"}).status == 409

      assert {:ok,
              %{
                messages: [%{"from" => "member"}, %{"from" => "requester", "text" => "The first"}],
                identity: %{"email" => "a@example.com"}
              }} =
               op(c, "dsr_submissions.get", %{id: s.id})

      # without pii:read nothing typed is shown
      key = %Actor{
        kind: :api_key,
        key_kind: :sk,
        id: "key_x",
        org_id: c.org_id,
        scopes: ["dsr:read"]
      }

      assert {:ok, masked} = Ops.run("dsr_submissions.get", key, %{env_id: c.env_id, id: s.id})

      assert %{identity: nil, contact_email: nil, answers: nil, messages: nil, documents: nil} =
               masked

      refute inspect(masked) =~ "a@example.com"
      assert Repo.exists?(from(a in Ket.Audit.Entry, where: a.op == "read:dsr_submissions.get"))

      assert http(:get, "status/" <> String.duplicate("A", 48) <> ".json").status == 404
      assert {:ok, %{status: "spam"}} = op(c, "dsr_submissions.mark_spam", %{id: s.id})
    end

    test "a reply that comes after a decision changes nothing and leaves no file", c do
      form!(c, "privacy", %{
        fields: [%{key: "email", kind: "email", required: true}, %{key: "proof", kind: "file"}]
      })

      s = verified(c, "privacy")
      ask = %{id: s.id, message: "Which account?"}
      assert {:ok, _} = op(c, "dsr_submissions.request_info", ask)
      stale = Repo.reload(s)

      # accepted while the reply was uploading
      Repo.update_all(from(x in Submission, where: x.id == ^s.id),
        set: [status: "accepted", info_requested_at: nil]
      )

      stored = fn ->
        c.tmp_dir |> Path.join("**") |> Path.wildcard() |> Enum.reject(&File.dir?/1)
      end

      before = stored.()
      reply = &Submissions.reply(&1, "The first", [%{field: "proof", data: @pdf}])
      assert {:error, %{code: :conflict, details: %{status: "accepted"}}} = reply.(stale)
      assert %{status: "accepted", files: []} = Repo.reload(s)
      assert stored.() == before

      Repo.update_all(from(x in Submission, where: x.id == ^s.id),
        set: [status: "needs_review", info_requested_at: stale.info_requested_at]
      )

      assert {:ok, %{files: [_]}} = reply.(stale)
      assert Repo.exists?(from(a in Ket.Audit.Entry, where: a.op == "dsr_submissions.replied"))
    end

    test "read answers under the labels of the form", c do
      form!(c, "privacy", %{
        locales: ["en", "de"],
        fields: [
          %{key: "email", kind: "email", required: true},
          %{
            key: "reason",
            kind: "select",
            label: %{en: "Why?", de: "Warum?"},
            options: [%{value: "a", label: %{en: "Privacy"}}, %{value: "b"}]
          }
        ]
      })

      assert {202, _} = submit("privacy", Map.put(ask(), :answers, %{reason: "a"}))

      assert {:ok, %{answers: %{"reason" => "a"}, fields: [email, reason]}} =
               op(c, "dsr_submissions.get", %{id: last().id})

      assert email == %{key: "email", label: "Email address", options: []}

      assert reason == %{
               key: "reason",
               label: "Why?",
               options: [%{value: "a", label: "Privacy"}, %{value: "b", label: "b"}]
             }
    end

    test "an app's backend submits for a person it signed in", c do
      form!(c, "privacy")

      input = %{
        form: "privacy",
        type: "access",
        jurisdiction: "gdpr",
        identity: %{app_user_id: "u_1"}
      }

      assert {:error, %{code: :invalid_input}} = op(c, "dsr_submissions.create", input)

      assert {:ok, %{submission: s, verify: nil, status_url: "https://" <> _}} =
               op(c, "dsr_submissions.create", Map.put(input, :verified, "app"))

      assert s.source == "api" and s.verified_via == ["app:" <> c.member]

      assert {:ok, %{verify: "link", status_url: nil}} =
               op(c, "dsr_submissions.create", put_in(input.identity[:email], "a@example.com"))
    end

    test "unconfirmed submissions expire, spam and old ones go, accepted ones keep the log line",
         c do
      form!(c, "privacy")
      at = fn days -> DateTime.add(DateTime.utc_now(), -days, :day) end

      set = fn s, fields ->
        Repo.update_all(from(x in Submission, where: x.id == ^s.id), set: fields)
      end

      open = verified(c, "privacy", "1@example.com")
      set.(open, status: "unverified", expires_at: at.(1))
      assert Submissions.expire() == 1
      assert %{status: "expired"} = Repo.reload(open)

      spam = verified(c, "privacy", "2@example.com")
      set.(spam, status: "spam", inserted_at: at.(8))
      done = verified(c, "privacy", "3@example.com")
      set.(done, status: "accepted", closed_at: at.(1100), inserted_at: at.(1200))
      Submissions.purge()

      assert Repo.reload(spam) == nil
      assert Repo.reload(open), "an expired one stays 90 days"

      assert %{
               identity_enc: nil,
               subject_hash: nil,
               request_type: "access",
               redacted_at: %DateTime{}
             } = Repo.reload(done)
    end
  end
end
