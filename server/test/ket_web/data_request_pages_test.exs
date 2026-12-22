defmodule KetWeb.DataRequestPagesTest do
  # The hosted pages of data request forms as a browser without JavaScript uses them (14 §16.1, §18, roadmap #275):
  # urlencoded posts of the page's own fields, redirects after every success, errors with what was typed. The answers
  # are recorded in apps/web/e2e/dsr/pages.json, which the Playwright suite of that directory serves to a real browser
  # (KET_WRITE_FIXTURES=1 writes it). Matching needs no analytics here; app env and Oban are global: not async.
  use Ket.RepoCase, async: false

  import Ket.Test.DataRequestsFixture
  import Plug.Conn
  import Plug.Test

  alias Ket.DataRequests.{Assets, Forms, Submission, Submissions, Tokens}
  alias Ket.Ops
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir
  @moduletag :capture_log
  @recordings "../apps/web/e2e/dsr/pages.json"
  @css File.read!("priv/static/dsr/page.css") |> String.trim()
  @browser {"accept", "text/html,application/xhtml+xml,*/*;q=0.8"}

  setup %{tmp_dir: dir} do
    c = ConnectorsFixture.tenancy()
    start(dir)
    Process.put(:recorded, [])
    old = Application.get_env(:ket, :ingest, [])
    geo = [trusted_proxies: ["203.0.113.7"], region_header: "cf-ipcountry"]
    Application.put_env(:ket, :ingest, Keyword.merge(old, geo))
    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
    Map.merge(c, %{env_id: c.env, org_id: c.org, project_id: c.project})
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, :env_id, c.env_id))

  defp page(path, headers \\ []),
    do: :get |> conn("/p/v1/dsr/" <> path) |> send_conn(headers: [@browser | headers])

  # what the browser posts: the hidden fields of the page's form with this `step` (nil: the main one) and `fields`
  defp post(from, path, fields, step \\ nil, headers \\ []) do
    forms = Regex.scan(~r/<form.*?<\/form>/s, from.resp_body) |> List.flatten()

    form =
      Enum.find(forms, &if(step, do: &1 =~ ~s(name="step" value="#{step}"), else: true)) ||
        flunk("no form #{step}")

    hidden =
      for [_, n, v] <- Regex.scan(~r/<input type="hidden" name="([^"]+)" value="([^"]*)">/, form),
          do: {n, v}

    # as the page's own address: a browser sends its origin with a post
    body = URI.encode_query(hidden ++ fields)

    conn =
      :post
      |> conn("/p/v1/dsr/" <> path, body)
      |> send_conn(
        headers: [
          @browser,
          {"content-type", "application/x-www-form-urlencoded"},
          {"origin", "https://ket.example.com"}
          | headers
        ]
      )

    Process.put(:posted, hidden ++ fields)
    conn
  end

  defp follow(conn) do
    assert conn.status == 303, conn.resp_body
    [location] = get_resp_header(conn, "location")
    page(String.replace_prefix(location, "/p/v1/dsr/", ""))
  end

  # keeps an answer for the browser suite, its random parts replaced
  defp record(conn, name) do
    post = if conn.method == "POST", do: Process.get(:posted)

    entry = %{
      name: name,
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      post: post && Enum.map(post, &Tuple.to_list/1),
      status: conn.status,
      headers:
        for(
          {k, v} <- conn.resp_headers,
          k in ~w(content-type location content-security-policy referrer-policy x-robots-tag
               ket-form-token ket-form-jurisdiction cache-control),
          into: %{},
          do: {k, v}
        ),
      body: same_order(conn.resp_body)
    }

    Process.put(:recorded, [entry | Process.get(:recorded)])
    conn
  end

  # the order of a map's atom keys follows the order the atoms were made in, so it can differ between runs
  defp same_order("{" <> _ = json), do: json |> Jason.decode!() |> Jason.encode!()
  defp same_order(html), do: html

  defp recorded do
    text =
      Process.get(:recorded) |> Enum.reverse() |> Jason.encode!(pretty: true) |> stable()

    if System.get_env("KET_WRITE_FIXTURES") == "1", do: File.write!(@recordings, text)

    assert File.read!(@recordings) == text,
           "run this test with KET_WRITE_FIXTURES=1 and commit #{@recordings}"
  end

  # ids, tokens, nonces, hashes and dates differ on every run
  defp stable(json) do
    json = String.replace(json, @css |> Jason.encode!() |> String.slice(1..-2//1), "{{page.css}}")

    json =
      Regex.replace(~r/page\.js\?v=[0-9a-f]+/, json, "page.js?v=1")
      |> String.replace(~r/nonce(=\\"|-)[A-Za-z0-9+\/]{22}==/, "nonce\\1NONCE")
      |> String.replace(~r/\d{10}\.\d+\.[\w-]{43}/, "1700000000.FORMTOKEN")
      |> String.replace(~r/20\d\d-\d\d-\d\d/, "2027-01-15")

    # the same id or link becomes the same number everywhere
    for {re, name} <- [
          {~r/ds[fs]_[0-9a-z]{26}/, "dsx"},
          {~r/(?<=status\/|verify\/|download\/)[\w-]{48}/, "token"}
        ],
        reduce: json do
      json ->
        re
        |> Regex.scan(json)
        |> List.flatten()
        |> Enum.uniq()
        |> Enum.with_index(1)
        |> Enum.reduce(json, fn {id, n}, json -> String.replace(json, id, "#{name}#{n}") end)
    end
  end

  @content %{
    en: %{
      strings: %{
        title: "Your data at Acme",
        intro_md:
          "Ask for a copy of your data, have it corrected or deleted. We answer within one month.",
        legal_md:
          "We use what you enter here only to handle your request. Read our [privacy policy](https://acme.example/privacy).",
        success_md: "**We received your request.** You can close this page."
      }
    },
    de: %{
      strings: %{
        title: "Ihre Daten bei Acme",
        intro_md: "Fordern Sie eine Kopie Ihrer Daten an oder lassen Sie sie löschen.",
        submit: "Anfrage senden",
        request_type: "Was möchten Sie tun?",
        jurisdiction: "Wo wohnen Sie?",
        "field.email": "E-Mail-Adresse",
        "type.access": "Meine Daten erhalten",
        "type.erase": "Meine Daten löschen"
      }
    }
  }
  @fields [
    %{key: "email", kind: "email", required: true},
    %{
      key: "correction",
      kind: "textarea",
      types: ["rectify"],
      required: true,
      help: %{en: "Name the field and both values."}
    },
    %{
      key: "proof",
      kind: "file",
      types: ["erase"],
      label: %{en: "Proof of identity"},
      help: %{en: "A PDF or a photo, only if we asked for it."}
    }
  ]

  test "a browser without JavaScript sends, confirms, follows and answers a request", c do
    form!(c, "privacy", %{
      locales: ["en", "de"],
      content: @content,
      fields: @fields,
      theme: %{accent: "#047857", radius: 8},
      protection: %{allowed_origins: ["http://localhost:4000"]}
    })

    # the form
    blank = page("acme/app/privacy", [{"cf-ipcountry", "DE"}]) |> record("form")
    assert blank.status == 200
    assert get_resp_header(blank, "content-type") == ["text/html; charset=utf-8"]
    assert get_resp_header(blank, "referrer-policy") == ["same-origin"]
    assert get_resp_header(blank, "cache-control") == ["no-store"]
    assert get_resp_header(blank, "x-robots-tag") == []
    [csp] = get_resp_header(blank, "content-security-policy")

    assert csp =~ "default-src 'none'" and csp =~ "form-action 'self'" and
             csp =~ "frame-ancestors http://localhost:4000"

    refute csp =~ "unsafe"
    [nonce] = Regex.run(~r/style-src 'nonce-([^']+)'/, csp, capture: :all_but_first)
    assert blank.resp_body =~ ~s(<style nonce="#{nonce}">)
    refute page("acme/app/privacy").resp_body =~ nonce
    assert blank.resp_body =~ ~s(<option value="gdpr" selected>)

    # its language, and English where a language has no text
    german = page("acme/app/privacy?lang=de") |> record("german")
    assert german.resp_body =~ "Anfrage senden"
    refute german.resp_body =~ "Send request"
    assert german.resp_body =~ "Correct my data"
    french = page("acme/app/privacy", [{"accept-language", "fr"}])
    assert french.resp_body =~ ~s(<html lang="en")
    assert page("acme/app/privacy?type=erase").resp_body =~ ~s(value="erase" required checked>)

    # nothing filled in: every error at once, 400
    empty = post(blank, "acme/app/privacy", [{"jurisdiction", "gdpr"}]) |> record("empty")
    assert empty.status == 400
    assert empty.resp_body =~ ~s(href="#f-type") and empty.resp_body =~ ~s(href="#f-email")

    # the token of the first load is kept: a new one would make a fast second try look like a robot
    [sent] =
      Regex.run(~r/name="form_token" value="([^"]+)"/, blank.resp_body, capture: :all_but_first)

    assert empty.resp_body =~ sent

    fields = [
      {"jurisdiction", "gdpr"},
      {"type", "access"},
      {"identity[email]", "nobody@example.com"},
      {"answers[correction]", "typed for another type"}
    ]

    ok = post(empty, "acme/app/privacy", fields) |> record("sent post")
    sent = follow(ok) |> record("sent")
    assert sent.resp_body =~ "Check your email"
    assert get_resp_header(sent, "x-robots-tag") == ["noindex"]
    assert Repo.one!(Submission).status == "unverified"
    assert Submissions.answers(Repo.one!(Submission)) == %{}, "the answer of another type"

    again =
      post(sent, "acme/app/privacy?" <> sent.query_string, [], "resend")
      |> record("resend post")
      |> follow()
      |> record("resent")

    assert again.resp_body =~ "We sent it again."

    # the link only asks; confirming answers with the status page
    drain()
    token = mails() |> List.last() |> link("verify")
    ask = page("verify/" <> token) |> record("verify")
    assert ask.status == 200 and ask.resp_body =~ "Get a copy of my data"
    assert Repo.one!(Submission).status == "unverified"

    confirmed = post(ask, "verify/" <> token, []) |> record("verify post")
    status = follow(confirmed) |> record("status")
    assert status.resp_body =~ "<strong>We received your request.</strong>"
    assert Repo.one!(Submission).status == "verified"
    # opened again, the link leads to the state
    assert follow(page("verify/" <> token)).resp_body =~ "Your privacy request"

    # a member asks, the person answers on the page
    s = Repo.one!(Submission)
    {:ok, _} = op(c, "dsr_submissions.request_info", %{id: s.id, message: "Which account?\n<b>"})
    path = "status/" <> Submissions.status_token(s)
    question = page(path) |> record("question")
    assert question.resp_body =~ "Which account?\n&lt;b&gt;"
    wrong = post(question, path <> "/reply", [{"text", " "}]) |> record("reply empty")
    assert wrong.status == 400 and wrong.resp_body =~ "Fill in this field."

    answered =
      post(wrong, path <> "/reply", [{"text", "The first one"}])
      |> record("reply post")
      |> follow()
      |> record("replied")

    assert answered.resp_body =~ "We received your answer."
    assert %{"text" => "The first one"} = List.last(Submissions.messages(Repo.reload(s)))
    # a second answer: nothing is asked any more
    assert follow(post(question, path <> "/reply", [{"text", "x"}])).resp_body =~ "In review"

    # no check for this type: the status at once
    out =
      post(blank, "acme/app/privacy", [
        {"jurisdiction", "ccpa"},
        {"type", "opt_out_sale"},
        {"identity[email]", "ca@example.com"}
      ])
      |> record("opt-out post")
      |> follow()
      |> record("opt-out")

    assert out.resp_body =~ "Received"

    # what the widget loads and sends: the same form, in JSON
    for {name, q} <- [{"widget", "html=1"}, {"widget user", "html=1&lang=en&user=1"}] do
      conn =
        :get
        |> conn("/p/v1/dsr/acme/app/privacy.json?" <> q)
        |> send_conn(headers: [{"origin", "http://localhost:4000"}])
        |> record(name)

      assert %{"html" => %{"form" => form, "css" => css, "success" => "<p>" <> _}} = json(conn)
      assert form =~ ~s(<form method="post" novalidate)
      assert css =~ ":host{color-scheme" and css =~ "#t-rectify"
      # a user token says who asks: the address is optional then
      assert String.contains?(form, ~s(id="f-email" data-need="")) == (name == "widget user")
    end

    # nobody's form, nobody's link, a closed form
    assert (page("acme/app/none") |> record("no form")).status == 404
    dead = page("status/" <> String.duplicate("A", 48)) |> record("dead link")
    assert dead.status == 404 and dead.resp_body =~ "invalid or has expired"
    assert page("verify/x").status == 404 and page("download/x").status == 404
    {:ok, _} = op(c, "dsr_forms.close", %{id: "privacy"})
    closed = page("acme/app/privacy") |> record("closed")
    assert closed.status == 410 and closed.resp_body =~ "This form is closed."
    assert post(blank, "acme/app/privacy", fields).status == 410
    # who submitted before it closed can still enter the code
    assert page("acme/app/privacy?step=code&submission=x").status == 200

    conn = :get |> conn("/p/v1/dsr/acme/app/privacy.json") |> send_conn()
    assert json(conn)["details"]["html"] =~ "<p>This form is closed."

    recorded()
  end

  test "a code instead of a link, and the export's two steps", c do
    form!(c, "code", %{verification: %{email: "code"}})
    blank = page("acme/app/code")

    fields = [
      {"jurisdiction", "gdpr"},
      {"type", "access"},
      {"identity[email]", "a@example.com"}
    ]

    code_page = blank |> post("acme/app/code", fields) |> follow()
    path = "acme/app/code?" <> code_page.query_string
    assert code_page.resp_body =~ ~s(autocomplete="one-time-code")
    drain()
    [mail] = mails()

    wrong = post(code_page, path, [{"code", "000000x"}], "verify")
    assert wrong.status == 400 and wrong.resp_body =~ "The code is wrong or has expired."

    assert wrong |> post(path, [{"code", code(mail)}], "verify") |> follow() |> Map.get(:status) ==
             200

    assert Repo.one!(Submission).status == "verified"

    # an id of nobody's gets the same page and the same answer
    other = page("acme/app/code?step=code&submission=%22%3E%3Cb%3E")
    assert other.status == 200 and other.resp_body =~ ~s(value="&quot;&gt;&lt;b&gt;")
    assert post(other, path, [{"code", "123456"}], "verify").status == 400

    # the export: a page that asks for the code, then the link; no redirect, which the page's policy would block
    s = Repo.one!(Submission)
    {token, hash} = Tokens.mint(s.id)
    {code, code_hash} = Tokens.code(s)

    Repo.update_all(from(x in Submission, where: x.id == ^s.id),
      set: [
        download_hash: hash,
        download_code_hash: code_hash,
        download_expires_at: DateTime.add(DateTime.utc_now(), 60)
      ]
    )

    ask = page("download/" <> token)
    assert ask.status == 200 and ask.resp_body =~ "Download your data"
    bad = post(ask, "download/" <> token, [{"code", "1"}])
    assert bad.status == 400 and bad.resp_body =~ ~s(id="e-code")
    # the code is right and there is no request with an export behind this submission
    none = post(bad, "download/" <> token, [{"code", code}])
    assert none.resp_body =~ "This download is no longer available."
  end

  test "refuses other sites, stale pages and robots in words", c do
    form!(c, "privacy", %{protection: %{max_answer_bytes: 1024}})
    blank = page("acme/app/privacy")

    foreign =
      :post
      |> conn("/p/v1/dsr/acme/app/privacy", "type=access")
      |> send_conn(
        headers: [
          @browser,
          {"content-type", "application/x-www-form-urlencoded"},
          {"origin", "https://evil.example"}
        ]
      )

    assert foreign.status == 403 and foreign.resp_body =~ "<h1>"

    fields = [
      {"jurisdiction", "gdpr"},
      {"type", "access"},
      {"identity[email]", "a@example.com"}
    ]

    stale = post(blank, "acme/app/privacy", fields ++ [{"form_token", "1.x"}])
    assert stale.status == 400
    assert stale.resp_body =~ "This page was open for too long."
    assert stale.resp_body =~ ~s(value="a@example.com")
    assert follow(post(stale, "acme/app/privacy", fields)).resp_body =~ "Check your email"

    # published again while the form was open: sent again at once with the token of the answer, it is no robot
    form!(c, "slow", %{protection: %{min_fill_s: 60}})
    open = page("acme/app/slow")
    {:ok, _} = op(c, "dsr_forms.publish", %{id: "slow"})
    # the first page was open for longer than the fill time
    {:ok, f} = Forms.get(c.env_id, "slow")
    old = Tokens.form(%{f | version: 1}, 90)
    stale = post(open, "acme/app/slow", fields ++ [{"form_token", old}])
    assert stale.status == 400 and stale.resp_body =~ "This page was open for too long."
    assert follow(post(stale, "acme/app/slow", fields)).resp_body =~ "Check your email"
    assert Repo.get_by!(Submission, form_id: f.id).status == "unverified"

    big = post(blank, "acme/app/privacy", [{"x", String.duplicate("a", 100_000)}])
    assert big.status == 413 and big.resp_body =~ "This file is too large."

    # a form for signed-in people only sends them to the app
    form!(c, "in-app", %{verification: %{user_token: "required"}})
    assert page("acme/app/in-app").resp_body =~ "Open this form from your account"
  end

  test "shows the captcha when it is asked for, under a policy for its server", c do
    cap!(c)

    form!(c, "privacy", %{
      protection: %{captcha: %{integration: "cap"}, rate: %{ip_per_hour: 1000, ip_per_day: 1000}}
    })

    blank = page("acme/app/privacy")
    refute blank.resp_body =~ "cap-widget"

    fields = [
      {"jurisdiction", "gdpr"},
      {"type", "access"},
      {"identity[email]", "a@example.com"}
    ]

    # an automated browser is suspicious
    robot = {"user-agent", "Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/140.0"}
    asked = post(blank, "acme/app/privacy", fields, nil, [robot])
    assert asked.status == 403
    assert asked.resp_body =~ "<cap-widget data-cap-api-endpoint=\"http://127.0.0.1"
    assert asked.resp_body =~ "<noscript>"
    [csp] = get_resp_header(asked, "content-security-policy")
    assert csp =~ "'wasm-unsafe-eval'" and csp =~ "connect-src http://127.0.0.1"

    form!(c, "always", %{protection: %{captcha: %{integration: "cap", mode: "always"}}})
    blank = page("acme/app/always")
    assert blank.resp_body =~ "/assets/widget.js"
    asked = post(blank, "acme/app/always", fields)
    assert asked.status == 403 and asked.resp_body =~ "Confirm that you are not a robot."
    ok = post(asked, "acme/app/always", fields ++ [{"cap-token", "good"}])
    assert ok.status == 303
  end

  test "serves the widget and tells how to embed the form", c do
    f = form!(c, "privacy", %{protection: %{allowed_origins: ["https://shop.example"]}})
    file = Assets.get("widget.js")
    conn = :get |> conn("/p/v1/dsr/widget.js") |> send_conn()
    assert conn.status == 200 and conn.resp_body == file.body
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert get_resp_header(conn, "cache-control") == ["public, max-age=3600"]

    pinned = :get |> conn("/p/v1/dsr/widget.js?v=" <> file.hash) |> send_conn()
    assert [cache] = get_resp_header(pinned, "cache-control")
    assert cache =~ "immutable"
    assert (:get |> conn("/p/v1/dsr/page.js") |> send_conn()).status == 200

    assert {:ok, %{url: url, allowed_origins: ["https://shop.example"], snippets: snippets}} =
             op(c, "dsr_forms.embed_code", %{id: f.id})

    assert Enum.map(snippets, & &1.kind) == ~w(script dialog pinned react js iframe link)
    assert Enum.all?(snippets, &(&1.content =~ url))
    pinned = Enum.find(snippets, &(&1.kind == "pinned")).content
    assert pinned =~ "sha384-" <> Base.encode64(:crypto.hash(:sha384, file.body))
  end

  test "the preview shows every page of the draft", c do
    f = form!(c, "privacy")

    for {page, text} <- [
          {"form", "Send request"},
          {"sent", "Check your email"},
          {"code", "Confirmation code"},
          {"verify", "Confirm your request"},
          {"status", "In review"},
          {"needs_info", "Your answer"},
          {"download", "Download your data"},
          {"closed", "This form is closed."}
        ] do
      assert {:ok, %{html: "<!doctype html>" <> html}} =
               op(c, "dsr_forms.preview", %{id: f.id, page: page, scheme: "dark"})

      assert html =~ text and html =~ "color-scheme:dark"
      refute html =~ "<script"
    end

    assert {:error, %{code: :invalid_input, message: m}} =
             op(c, "dsr_forms.update", %{id: f.id, theme: %{accent: "red"}})

    assert m =~ "theme.accent"

    # changes on top of the draft are shown and not saved
    draft = %{content: %{en: %{strings: %{title: "Tried title"}}}}
    assert {:ok, %{html: html}} = op(c, "dsr_forms.preview", %{id: f.id, draft: draft})
    assert html =~ "Tried title"
    assert {:ok, %{html: html}} = op(c, "dsr_forms.preview", %{id: f.id})
    refute html =~ "Tried title"
    bad = %{theme: %{accent: "red"}}
    assert {:error, %{code: :invalid_input}} = op(c, "dsr_forms.preview", %{id: f.id, draft: bad})
  end

  test "an uploaded logo is stored and shown by its address", c do
    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><path d="M0 0h8v8z"/></svg>)

    f = form!(c, "privacy", %{theme: %{radius: 4, logo_data: Base.encode64(svg)}})
    assert {:ok, %{theme: theme}} = op(c, "dsr_forms.get", %{id: f.id})
    assert %{"logo" => "/api/v1/icons/" <> file, "radius" => 4} = theme
    refute is_map_key(theme, "logo_data")
    assert {:ok, _, "image/svg+xml"} = Ket.Icons.fetch(file)
    assert page("acme/app/privacy").resp_body =~ ~s(src="/api/v1/icons/#{file}")

    assert {:error, %{code: :invalid_input}} =
             op(c, "dsr_forms.update", %{id: f.id, theme: %{logo_data: "bm90IGFuIGltYWdl"}})
  end
end
