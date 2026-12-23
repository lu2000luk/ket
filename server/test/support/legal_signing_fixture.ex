defmodule Ket.Test.LegalSigningFixture do
  @moduledoc """
  Shared setup of the e-signature tests (22 §14, #426): two members, company facts, documents ready to sign and the
  public pages as a browser without JavaScript uses them (cookies, the hidden fields of a form, redirects). Mail and
  Oban come from `Ket.Test.DataRequestsFixture`; PDFs from a fake renderer (the real one: legal/render_e2e_test.exs).
  """
  use Boundary, check: [in: false, out: false]

  import ExUnit.Assertions
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Legal, Ops, Repo}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.{ConnectorsFixture, DataRequestsFixture}

  defmodule FakeRenderer do
    @moduledoc false
    @missing "漢"

    def legal(input, _opts) do
      pdf = "%PDF-1.7\n" <> :erlang.term_to_binary(input, [:deterministic]) <> "\n%%EOF"

      fields =
        for {%{r: runs}, i} <- Enum.with_index(input.blocks),
            %{f: kind, w: role, l: label} <- runs do
          %{
            "kind" => kind,
            "role" => role,
            "page" => 1,
            "x" => 56,
            "y" => 700 - 50 * i,
            "w" => 180,
            "h" => 42
          }
          |> Map.put("label", label)
        end

      {:ok, %{pdf: pdf, pages: 1, fields: fields}}
    end

    def legal_info(pdf, text, _opts) do
      pages = if pdf, do: [%{w: 595.28, h: 841.89}, %{w: 595.28, h: 841.89}], else: []
      {:ok, %{pages: pages, missing: if(text =~ @missing, do: [@missing], else: [])}}
    end

    def legal_stamp(pdf, input, _opts) do
      send(self(), {:stamped, input})
      update = "\n% stamped " <> Base.encode64(:erlang.term_to_binary(input, [:deterministic]))

      case input[:seal] do
        nil ->
          {:ok, %{update: update <> "\n%%EOF", missing: [], contents: nil}}

        %{size: size} ->
          head = update <> "\n/Contents <"
          digits = String.duplicate("0", size * 2)
          at = byte_size(pdf) + byte_size(head)

          {:ok,
           %{
             update: head <> digits <> ">\n%%EOF",
             missing: [],
             contents: %{at: at, length: size * 2}
           }}
      end
    end
  end

  @doc "Tenancy, mail, storage, a company and the members `admin` and `boss` (both org admins, `boss` may sign)."
  def start(tmp_dir) do
    c = ConnectorsFixture.tenancy()
    DataRequestsFixture.start(tmp_dir)
    Application.put_env(:ket, Legal, renderer: FakeRenderer)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:ket, Legal) end)

    boss = Repo.insert!(%Member{email: "jo@acme.example", name: "Jo Doe"})
    Repo.insert!(%Membership{org_id: c.org, member_id: boss.id, role: "admin"})
    c = Map.merge(c, %{p: c.project, boss: %Actor{kind: :member, id: boss.id, org_id: c.org}})

    {:ok, _} =
      run(c, "legal_settings.update", %{
        "company" => %{"legal_name" => "Acme Ltd", "privacy_email" => "privacy@acme.example"},
        "signing_authorities" => [boss.id]
      })

    c
  end

  def run(c, op, params \\ %{}, actor \\ nil),
    do:
      Ops.run(op, actor || c.admin, Map.put(params, "project_id", c.p),
        ip: "198.51.100.9",
        user_agent: "Mozilla/5.0 Firefox/140.0"
      )

  def run!(c, op, params \\ %{}, actor \\ nil) do
    assert {:ok, out} = run(c, op, params, actor)
    out
  end

  @body """
  # Mutual NDA

  Between {{ owner.legal_name }} and {{ party.legal_name }}. Both keep what they learn from each other to themselves.

  | Term | Value |
  |---|---|
  | Months | 24 |

  {% signature "party" %}

  {% date_signed "party" %}

  {% signature "owner" %}
  """

  @doc "A ready document of a stored template with signature boxes for the party and the owner."
  def document!(c, body \\ @body) do
    if match?({:error, _}, run(c, "legal_templates.get", %{"id" => "nda"})) do
      locales = %{"en" => %{"title" => "Mutual NDA", "body" => body}}
      content = %{"default_locale" => "en", "locales" => locales}
      run!(c, "legal_templates.create", %{"key" => "nda", "name" => "NDA", "content" => content})
      run!(c, "legal_templates.publish", %{"id" => "nda"})
    end

    party = %{"legal_name" => "Example GmbH"}
    in_ = %{"template" => "nda", "party" => party, "render" => true, "env_id" => c.env}
    run!(c, "legal_documents.create", in_)
  end

  @erika %{"name" => "Erika Muster", "email" => "erika@example.com", "title" => "CEO"}
  def erika, do: @erika

  @doc "An envelope on its way: `signers` (default Erika, then the boss), `attrs` of `legal_envelopes.create`."
  def sent!(c, signers \\ nil, attrs \\ %{}) do
    {body, attrs} = Map.pop(attrs, "body", @body)
    d = document!(c, body)
    signers = signers || [@erika, %{"role" => "owner", "member_id" => c.boss.id}]
    attrs = Map.merge(%{"document_id" => d.id, "signers" => signers}, attrs)
    e = run!(c, "legal_envelopes.create", attrs)
    assert e.status == "draft"
    e = run!(c, "legal_envelopes.send", %{"id" => e.id})
    DataRequestsFixture.drain()
    e
  end

  def get(c, e), do: run!(c, "legal_envelopes.get", %{"id" => e.id})

  @doc """
  `openssl cms -verify -cades` of a detached signature: its output and exit code. The certificate inside is the trust
  anchor (a self-signed or test one), so the signed attributes are checked too.
  """
  def openssl(sig, data, dir) do
    [s, d, c] = for f <- ~w(sig.der data.bin certs.pem), do: Path.join(dir, f)
    File.write!(s, sig)
    File.write!(d, data)

    {_, 0} =
      System.cmd("openssl", ~w(pkcs7 -inform DER -in #{s} -print_certs -out #{c}),
        stderr_to_stdout: true
      )

    trust = ~w(-CAfile #{c} -partial_chain -purpose any)
    args = ~w(cms -verify -cades -binary -inform DER -in #{s} -content #{d} -out /dev/null)
    System.cmd("openssl", args ++ trust, stderr_to_stdout: true)
  end

  # --- the browser ---------------------------------------------------------------------------------------------------

  @doc "The path of the signing page in a mail."
  def link(mail) do
    assert [_, path] = Regex.run(~r{https://ket\.example\.com(/p/v1/sign/[\w-]+)}, mail.text)
    path
  end

  @doc "GETs a page; the cookie of an earlier check goes along (process dictionary, one browser per test)."
  def page(path), do: :get |> conn(path) |> send_browser()

  @doc "Posts the form with this `step` of the page `from`, with its hidden and preset fields under `fields`."
  def post(from, step, fields \\ []) do
    form =
      ~r/<form.*?<\/form>/s
      |> Regex.scan(from.resp_body)
      |> List.flatten()
      |> Enum.find(&(&1 =~ ~s(name="step" value="#{step}"))) ||
        flunk("no form #{step} in #{from.resp_body}")

    preset =
      for [_, n, v] <- Regex.scan(~r/<input type="hidden" name="([^"]+)" value="([^"]*)">/, form),
          do: {n, v}

    fields = Enum.map(fields, fn {k, v} -> {to_string(k), v} end)
    names = Enum.map(fields, &elem(&1, 0))
    fields = Enum.reject(preset, &(elem(&1, 0) in names)) ++ fields

    :post
    |> conn(from.request_path, URI.encode_query(fields))
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> put_req_header("origin", "https://ket.example.com")
    |> send_browser()
  end

  def follow(conn) do
    assert conn.status == 303, conn.resp_body
    [to] = get_resp_header(conn, "location")
    page(to)
  end

  def send_browser(conn) do
    conn =
      Enum.reduce(Process.get(:jar, %{}), conn, fn {k, v}, conn -> put_req_cookie(conn, k, v) end)

    conn =
      DataRequestsFixture.send_conn(conn,
        headers: [
          {"accept", "text/html"},
          {"user-agent", "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"}
        ]
      )

    set = for {k, %{value: v}} <- conn.resp_cookies, into: %{}, do: {k, v}
    Process.put(:jar, Map.merge(Process.get(:jar, %{}), set))
    conn
  end

  @doc "Another person's browser."
  def new_browser, do: Process.delete(:jar)

  def code(mail), do: Regex.run(~r/\b(\d{6})\b/, mail.text) |> List.last()

  @doc "Through the emailed code to the page with the document."
  def verified!(path) do
    p = page(path)
    assert p.resp_body =~ "erika" == false
    p = p |> post("send_code") |> follow()
    DataRequestsFixture.drain()
    [mail] = DataRequestsFixture.mails()
    p |> post("code", code: code(mail)) |> follow()
  end

  @doc "A line longer than the least a drawn signature needs."
  def strokes, do: [[[40, 120], [120, 40], [200, 130], [320, 60]], [[60, 150], [340, 140]]]
end
