defmodule Ket.Legal.OpsTest do
  # The legal.* Ops (22 §18, #424): templates, parties, documents, facts and settings; masking, permissions, sealed
  # storage and downloads, repo templates at the deployed commit, reminders. PDFs come from a fake renderer (the real
  # one: legal/render_e2e_test.exs). Changes the storage, vault and renderer config: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Legal, Ops, Storage, Tenancy, Vault}
  alias Ket.AI.ProviderRow
  alias Ket.Audit.Entry
  alias Ket.Git.Store

  alias Ket.Legal.{
    Builtin,
    Document,
    DocumentVersion,
    Party,
    Render,
    Sealed,
    Source,
    Template,
    TemplateVersion
  }

  alias Ket.Scripts.Bridge.{Catalog, Dispatch}
  alias Ket.Scripts.Capabilities
  alias Ket.Scripts.GitDeploy
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Webhooks.Endpoint

  defmodule FakeRenderer do
    @moduledoc false
    def legal(input, _opts) do
      send(self(), {:legal_input, input})
      pdf = "%PDF-1.7\n" <> :erlang.term_to_binary(input, [:deterministic]) <> "\n%%EOF"

      fields =
        for %{r: runs} <- input.blocks, %{f: kind, w: role} <- runs do
          %{
            "kind" => kind,
            "role" => role,
            "page" => 1,
            "x" => 56,
            "y" => 100,
            "w" => 180,
            "h" => 42
          }
        end

      {:ok, %{pdf: pdf, pages: 1, fields: fields}}
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "ket-legal-#{System.unique_integer([:positive])}")
    vault = Application.get_env(:ket, Vault)
    Application.put_env(:ket, Storage, root: root)
    Application.put_env(:ket, Legal, renderer: FakeRenderer)

    on_exit(fn ->
      Application.delete_env(:ket, Storage)
      Application.delete_env(:ket, Legal)
      Application.put_env(:ket, Vault, vault)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    envs =
      for {slug, kind} <- [{"dev", :development}, {"production", :production}], into: %{} do
        {:ok, e} =
          Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: kind})

        {slug, e}
      end

    member = fn email, org_role, project_role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: org_role})

      if project_role,
        do: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: project_role})

      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"}
    end

    admin = member.("admin@b.c", "admin", nil)

    %{
      org: org,
      p: p.id,
      root: root,
      envs: envs,
      admin: admin,
      lead: member.("lead@b.c", "member", "project_admin"),
      dev: member.("dev@b.c", "member", "developer"),
      viewer: member.("viewer@b.c", "member", "viewer"),
      # a token that may read legal documents but no personal data
      reader: %{admin | scopes: ["legal:read"]}
    }
  end

  defp run(c, op, params \\ %{}, actor \\ nil),
    do: Ops.run(op, actor || c.admin, Map.put(params, "project_id", c.p))

  defp company(c) do
    {:ok, _} =
      run(c, "legal_settings.update", %{
        "company" => %{
          "legal_name" => "Acme Ltd",
          "address" => "Dublin",
          "email" => "hi@acme.example"
        }
      })
  end

  @party %{
    "legal_name" => "Example GmbH",
    "address" => "Berlin",
    "country" => "DE",
    "signatory" => %{"name" => "Max Muster", "title" => "CEO", "email" => "max@example.com"},
    "contacts" => [%{"name" => "Eva Beispiel", "email" => "eva_b@example.com"}]
  }

  defp party(c) do
    {:ok, p} = run(c, "legal_parties.create", @party)
    p
  end

  defp nda(c, body, extra \\ %{}) do
    content =
      Map.merge(
        %{"default_locale" => "en", "locales" => %{"en" => %{"title" => "NDA", "body" => body}}},
        extra
      )

    {:ok, t} =
      run(c, "legal_templates.create", %{"key" => "nda", "name" => "NDA", "content" => content})

    t
  end

  defp audit(op), do: Repo.all(from(e in Entry, where: e.op == ^op))

  defp count(schema), do: Repo.aggregate(schema, :count)

  describe "templates" do
    test "built-in ones are listed once and read-only", c do
      assert {:ok, %{templates: ts, next: nil}} = run(c, "legal_templates.list")
      assert length(ts) == 7 and Enum.all?(ts, &(&1.source == "builtin" and &1.version == 1))

      assert {:ok, %{templates: [%{key: "ket-dpa"}]}} =
               run(c, "legal_templates.list", %{"type" => "dpa"})

      assert count(Template) == 7

      # an upgrade that changed a text makes version 2; documents keep the one they pinned
      Repo.update_all(from(v in TemplateVersion, where: v.version == 1),
        set: [digest: "old"]
      )

      :ok = Builtin.ensure(c.p)

      assert {:ok, %{version: 2}} =
               run(c, "legal_templates.get", %{"id" => "ket-dpa"}) |> template()

      for {op, extra} <- [
            {"legal_templates.update", %{"name" => "x"}},
            {"legal_templates.publish", %{}},
            {"legal_templates.delete", %{}}
          ] do
        assert {:error, %{code: :conflict, message: m}} =
                 run(c, op, Map.put(extra, "id", "ket-dpa"))

        assert m =~ "built in"
      end
    end

    defp template({:ok, %{template: t}}), do: {:ok, t}
    defp template(other), do: other

    test "stored: lint errors, draft, publish, versions, diff, duplicate, delete", c do
      bad = %{
        "default_locale" => "en",
        "locales" => %{"en" => %{"title" => "x", "body" => "{{ party.nope }}"}}
      }

      assert {:error, %{code: :invalid_input, details: %{errors: [%{locale: "en", message: m}]}}} =
               run(c, "legal_templates.create", %{
                 "key" => "nda",
                 "name" => "NDA",
                 "content" => bad
               })

      assert m =~ "party.nope is not a party field"

      assert {:error, %{message: m}} =
               run(c, "legal_templates.create", %{
                 "key" => "ket-x",
                 "name" => "x",
                 "content" => bad
               })

      assert m =~ "built-in"

      t = nda(c, "one\ntwo")
      assert %{version: 0, has_draft: true, source: "stored"} = t

      party = party(c)

      assert {:error, %{code: :conflict, message: m}} =
               run(c, "legal_documents.create", %{"template" => "nda", "party_id" => party.id})

      assert m =~ "never published"

      assert {:ok, _} = run(c, "legal_templates.publish", %{"id" => "nda", "note" => "first"})
      assert {:error, %{message: m}} = run(c, "legal_templates.publish", %{"id" => "nda"})
      assert m =~ "no unpublished changes"

      locales = %{"en" => %{"title" => "NDA", "body" => "one\nthree"}}

      assert {:ok, _} =
               run(c, "legal_templates.update", %{
                 "id" => "nda",
                 "content" => %{"locales" => locales}
               })

      assert {:ok, _} = run(c, "legal_templates.publish", %{"id" => "nda"})

      assert {:ok, %{versions: [%{version: 2}, %{version: 1, note: "first"}]}} =
               run(c, "legal_templates.versions", %{"id" => "nda"})

      assert {:ok, d} = run(c, "legal_templates.diff", %{"id" => "nda", "from" => 1, "to" => 2})
      assert inspect(d) =~ "-two" and inspect(d) =~ "+three"

      assert {:ok, _} =
               run(c, "legal_templates.duplicate", %{"id" => "ket-dpa", "key" => "our-dpa"})

      assert {:error, _} =
               run(c, "legal_templates.duplicate", %{"id" => "ket-dpa", "key" => "our-dpa"})

      assert {:ok, _} = run(c, "legal_templates.delete", %{"id" => "our-dpa"})
      assert {:error, %{code: :not_found}} = run(c, "legal_templates.get", %{"id" => "our-dpa"})
      # the key is free again
      assert {:ok, _} =
               run(c, "legal_templates.duplicate", %{"id" => "ket-dpa", "key" => "our-dpa"})
    end

    test "preview fills unsaved content, names what is empty and hides people without pii:read",
         c do
      company(c)
      p = party(c)
      body = "{{ owner.legal_name }}, {{ party.signatory_name }}, {{ party.vat_number }}"
      locales = %{"en" => %{"title" => "NDA", "body" => body}}
      nda(c, "x")

      in_ = %{
        "id" => "nda",
        "party_id" => p.id,
        "content" => %{"locales" => locales},
        "pdf" => true
      }

      assert {:ok, out} = run(c, "legal_templates.preview", in_)
      assert out.markdown == "Acme Ltd, Max Muster, \\[party.vat_number\\]"
      assert out.missing == ["party.vat_number"] and out.pages == 1
      assert "%PDF" <> _ = Base.decode64!(out.pdf)

      writer = %{c.admin | scopes: ["legal:write"]}
      assert {:ok, out} = run(c, "legal_templates.preview", in_, writer)
      refute out.markdown =~ "Max"
      assert "party.signatory_name" in out.missing
      assert count(Document) == 0
    end
  end

  test "parties: people are sealed, masked without pii:read, kept out of the audit log and erased",
       c do
    p = party(c)
    assert %{signatory: %{"name" => "Max Muster"}, masked: false, country: "DE"} = p

    row = Repo.get!(Party, p.id)
    assert row.kid == "test"
    refute row.sealed =~ "Muster" or inspect(row) =~ "Muster"

    assert {:ok, %{signatory: nil, contacts: [], masked: true, legal_name: "Example GmbH"}} =
             run(c, "legal_parties.get", %{"id" => p.id}, c.reader)

    assert {:ok, %{parties: [%{masked: true}]}} =
             run(c, "legal_parties.list", %{"q" => "example"}, c.reader)

    assert {:error, %{message: m}} =
             run(c, "legal_parties.update", %{"id" => p.id, "contacts" => [%{"email" => "nope"}]})

    assert m =~ "not an email"

    assert {:ok, %{vat_number: "DE1", signatory: %{"name" => "Neu"}, contacts: [_]}} =
             run(c, "legal_parties.update", %{
               "id" => p.id,
               "vat_number" => "DE1",
               "signatory" => %{"name" => "Neu"}
             })

    assert {:ok, %{vat_number: nil}} =
             run(c, "legal_parties.update", %{"id" => p.id, "vat_number" => nil})

    assert {:error, _} = run(c, "legal_parties.update", %{"id" => p.id, "country" => "Germany"})

    logged =
      inspect(audit("legal_parties.create") ++ audit("legal_parties.update"),
        limit: :infinity,
        printable_limit: :infinity
      )

    assert logged =~ "Example GmbH"
    refute logged =~ "Muster" or logged =~ "eva_b" or logged =~ "Neu"

    # an agent or script must confirm; a member's delete erases the people
    assert {:error, %{code: :forbidden}} = run(c, "legal_parties.delete", %{"id" => p.id}, c.lead)
    assert {:ok, _} = run(c, "legal_parties.delete", %{"id" => p.id})
    assert %{sealed: nil, kid: nil} = Repo.get!(Party, p.id)
    assert {:error, %{code: :not_found}} = run(c, "legal_parties.get", %{"id" => p.id})
  end

  describe "documents" do
    test "issue, download, change, render again, diff, archive", c do
      company(c)
      p = party(c)

      assert {:error, %{code: :invalid_input, message: m}} =
               run(c, "legal_documents.create", %{"template" => "ket-dpa"})

      assert m =~ "signed by a customer"

      assert {:error, %{message: m}} =
               run(c, "legal_documents.create", %{"template" => "ket-terms", "party_id" => p.id})

      assert m =~ "leave the party out"

      in_ = %{
        "template" => "ket-dpa",
        "party_id" => p.id,
        "effective_at" => "2027-01-01",
        "tags" => ["q1"],
        "render" => true
      }

      assert {:ok, %{id: id, document: d, version: v}} = run(c, "legal_documents.create", in_)
      year = Date.utc_today().year

      assert d.number == "DPA-#{year}-0001" and d.status == "ready" and
               d.party_name == "Example GmbH"

      assert v.version == 1 and v.sha256 =~ ~r/\A[0-9a-f]{64}\z/

      assert {:ok, got} = run(c, "legal_documents.get", %{"id" => d.number})
      assert got.markdown =~ "Max Muster" and got.html =~ "<h1>Data Processing Agreement</h1>"

      assert Enum.sort(Enum.map(got.fields, &{&1["kind"], &1["role"]})) ==
               [
                 {"date_signed", "owner"},
                 {"date_signed", "party"},
                 {"signature", "owner"},
                 {"signature", "party"}
               ]

      # at rest: neither the row nor the object can be read without the vault key
      row = Repo.get_by!(DocumentVersion, document_id: id)
      refute row.sealed =~ "Data Processing"
      assert row.facts["env"]["slug"] == "production"
      assert "KLF1" <> _ = stored = File.read!(Path.join(c.root, row.pdf_key))
      refute stored =~ "%PDF"

      assert {:ok, %{url: url, data: nil, sha256: sha}} =
               run(c, "legal_documents.download", %{"id" => id})

      assert {200, "application/pdf" <> _, pdf} = fetch(url)
      assert Render.sha256(pdf) == sha

      assert {:ok, %{data: b64, url: nil}} =
               run(c, "legal_documents.download", %{"id" => id, "inline" => true})

      assert Base.decode64!(b64) == pdf

      # a damaged object is an error, never wrong bytes
      File.write!(
        Path.join(c.root, row.pdf_key),
        binary_part(stored, 0, byte_size(stored) - 1) <> <<0>>
      )

      assert {:error, %{code: :not_found}} =
               run(c, "legal_documents.download", %{"id" => id, "inline" => true})

      File.write!(Path.join(c.root, row.pdf_key), stored)

      assert {:ok, %{status: "draft"}} =
               run(c, "legal_documents.update", %{"id" => id, "vars" => %{"breach_hours" => 24}})

      assert {:error, _} =
               run(c, "legal_documents.update", %{"id" => id, "vars" => %{"nope" => 1}})

      assert {:ok, %{version: %{version: 2, note: "24 h"}}} =
               run(c, "legal_documents.render", %{"id" => id, "note" => "24 h"})

      assert {:ok, diff} = run(c, "legal_documents.diff", %{"id" => id, "from" => 1, "to" => 2})

      assert inspect(diff, limit: :infinity, printable_limit: :infinity) =~
               "no later than 24 hours"

      assert {:ok, %{versions: [%{version: 2}, %{version: 1}]}} =
               run(c, "legal_documents.versions", %{"id" => id})

      assert {:error, %{code: :conflict, message: m}} =
               run(c, "legal_parties.delete", %{"id" => p.id})

      assert m =~ "archive them first"
      assert {:ok, _} = run(c, "legal_documents.archive", %{"id" => id})

      assert {:error, %{code: :conflict}} =
               run(c, "legal_documents.update", %{"id" => id, "title" => "x"})

      assert {:ok, %{documents: []}} = run(c, "legal_documents.list")

      assert {:ok, %{documents: [_]}} =
               run(c, "legal_documents.list", %{"status" => "archived", "tag" => "q1"})

      logged =
        inspect(audit("legal_documents.create") ++ audit("legal_documents.render"),
          limit: :infinity,
          printable_limit: :infinity
        )

      assert logged =~ "DPA-#{year}-0001"
      refute logged =~ "Muster"
    end

    defp fetch(url) do
      token = url |> String.split("/api/v1/objects/") |> List.last()
      conn = KetWeb.Objects.call(Plug.Test.conn(:get, "/api/v1/objects/" <> token), token)
      {conn.status, conn |> Plug.Conn.get_resp_header("content-type") |> hd(), conn.resp_body}
    end

    test "without pii:read the people read as dots and the PDF is refused", c do
      company(c)
      in_ = %{"template" => "ket-dpa", "party" => @party, "render" => true}
      assert {:ok, %{id: id}} = run(c, "legal_documents.create", in_)
      assert count(Party) == 1

      assert {:ok, %{markdown: md, masked: true, html: html}} =
               run(c, "legal_documents.get", %{"id" => id}, c.reader)

      for name <- ["Max Muster", "Eva", "eva_b", "eva\\_b"],
          do: refute(md =~ name or html =~ name)

      assert md =~ "Example GmbH" and md =~ "•••"

      assert {:error, %{code: :forbidden, message: m}} =
               run(c, "legal_documents.download", %{"id" => id}, c.reader)

      assert m =~ "pii:read"

      # no counterparty, nothing personal
      assert {:ok, %{id: id}} =
               run(c, "legal_documents.create", %{
                 "template" => "ket-subprocessors",
                 "render" => true
               })

      assert {:ok, %{url: _}} = run(c, "legal_documents.download", %{"id" => id}, c.reader)
    end

    test "empty variables stop the render and nothing is stored", c do
      in_ = %{"template" => "ket-terms", "render" => true}

      assert {:error, %{code: :invalid_input, message: m, details: %{missing: missing}}} =
               run(c, "legal_documents.create", in_)

      assert "owner.governing_law" in missing and m =~ "legal_settings.update"
      assert count(Document) == 0

      assert {:ok, %{id: id, version: nil, document: %{status: "draft"}}} =
               run(c, "legal_documents.create", %{"template" => "ket-terms"})

      assert {:ok, %{version: nil, markdown: nil}} = run(c, "legal_documents.get", %{"id" => id})

      assert {:error, %{code: :conflict, message: m}} =
               run(c, "legal_documents.download", %{"id" => id})

      assert m =~ "never rendered"
      assert {:error, _} = run(c, "legal_documents.render", %{"id" => id})
      assert count(DocumentVersion) == 0
    end

    test "an uploaded PDF is kept byte for byte", c do
      p = party(c)
      pdf = "%PDF-1.4\nhello\n%%EOF\n"
      in_ = %{"pdf" => Base.encode64(pdf), "title" => "Order form", "party_id" => p.id}
      assert {:ok, %{id: id, version: v}} = run(c, "legal_documents.create_from_pdf", in_)
      assert v.source == "uploaded" and v.sha256 == Render.sha256(pdf)

      assert {:ok, %{data: b64}} =
               run(c, "legal_documents.download", %{"id" => id, "inline" => true})

      assert Base.decode64!(b64) == pdf
      assert {:error, %{code: :conflict}} = run(c, "legal_documents.render", %{"id" => id})
      # nobody knows whose names an upload holds
      assert {:error, %{code: :forbidden}} =
               run(c, "legal_documents.download", %{"id" => id}, c.reader)

      for {bin, word} <- [
            {"hello", "complete PDF"},
            {"%PDF-1.4 /Encrypt 1 0 R %%EOF", "password-protected"}
          ] do
        assert {:error, %{code: :invalid_input, message: m}} =
                 run(c, "legal_documents.create_from_pdf", %{in_ | "pdf" => Base.encode64(bin)})

        assert m =~ word
      end
    end

    test "a render that raced with a change is refused", c do
      company(c)
      p = party(c)
      nda(c, "{{ party.legal_name }}")
      {:ok, _} = run(c, "legal_templates.publish", %{"id" => "nda"})

      {:ok, %{id: id}} =
        run(c, "legal_documents.create", %{"template" => "nda", "party_id" => p.id})

      d = Repo.get!(Document, id)
      {:ok, built} = Legal.Documents.build(d, %{org_id: c.org.id, project_id: c.p})
      {:ok, _} = run(c, "legal_documents.update", %{"id" => id, "title" => "New"})

      assert File.exists?(Path.join(c.root, built.pdf_key))

      # also when the row was read before the change was committed
      for d <- [d, Repo.get!(Document, id)] do
        assert {:error, %{code: :conflict, message: m}} =
                 Legal.Documents.or_discard(built, fn ->
                   Legal.Documents.add_version(d, built, %{})
                 end)

        assert m =~ "render it again"
      end

      assert %{status: "draft", current_version: 0} = Repo.get!(Document, id)
      assert count(DocumentVersion) == 0
      refute File.exists?(Path.join(c.root, built.pdf_key))

      # an exception deletes the file too
      {:ok, built} =
        Legal.Documents.build(Repo.get!(Document, id), %{org_id: c.org.id, project_id: c.p})

      assert File.exists?(Path.join(c.root, built.pdf_key))

      assert_raise RuntimeError, "commit failed", fn ->
        Legal.Documents.or_discard(built, fn -> raise "commit failed" end)
      end

      refute File.exists?(Path.join(c.root, built.pdf_key))
    end

    test "a new template version reaches a document only when asked", c do
      company(c)
      p = party(c)
      nda(c, "v1 {{ party.legal_name }}")
      {:ok, _} = run(c, "legal_templates.publish", %{"id" => "nda"})

      {:ok, %{id: id}} =
        run(c, "legal_documents.create", %{
          "template" => "nda",
          "party_id" => p.id,
          "render" => true
        })

      locales = %{"en" => %{"title" => "NDA", "body" => "v2 {{ party.legal_name }}"}}

      {:ok, _} =
        run(c, "legal_templates.update", %{"id" => "nda", "content" => %{"locales" => locales}})

      {:ok, _} = run(c, "legal_templates.publish", %{"id" => "nda"})

      {:ok, _} = run(c, "legal_documents.render", %{"id" => id})
      assert {:ok, %{markdown: "v1 " <> _}} = run(c, "legal_documents.get", %{"id" => id})

      assert {:ok, %{template_version: 2}} =
               run(c, "legal_documents.update", %{"id" => id, "update_template" => true})

      {:ok, _} = run(c, "legal_documents.render", %{"id" => id})
      assert {:ok, %{markdown: "v2 " <> _}} = run(c, "legal_documents.get", %{"id" => id})
    end
  end

  test "roles: project_admin writes, others below read nothing or cannot delete", c do
    assert {:ok, _} = run(c, "legal_templates.list", %{}, c.lead)
    assert {:ok, _} = run(c, "legal_parties.create", @party, c.lead)

    assert {:error, %{code: :forbidden}} =
             run(c, "legal_settings.update", %{"company" => %{}}, c.lead)

    for a <- [c.dev, c.viewer],
        op <- ["legal_templates.list", "legal_parties.list", "legal_documents.list"],
        do: assert({:error, %{code: :forbidden}} = run(c, op, %{}, a))
  end

  test "settings merge, clear and refuse unknown facts", c do
    company(c)

    assert {:ok,
            %{company: %{"legal_name" => "Acme Ltd", "vat_number" => "IE1"}, paper: "letter"}} =
             run(c, "legal_settings.update", %{
               "company" => %{"vat_number" => "IE1"},
               "paper" => "letter"
             })

    assert {:ok, %{company: %{"legal_name" => "Acme Ltd", "vat_number" => nil}}} =
             run(c, "legal_settings.update", %{"company" => %{"vat_number" => nil}})

    assert {:error, _} = run(c, "legal_settings.update", %{"company" => %{"nope" => "x"}})
    assert {:ok, %{default_locale: "en", page_texts: texts}} = run(c, "legal_settings.get")
    assert texts["subscribe_button"] == "Subscribe"

    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><path d="M0 0h8v8z"/></svg>)

    theme = %{"accent" => "#1d4ed8", "logo_data" => Base.encode64(svg)}

    assert {:ok, %{page: %{"theme" => stored}}} =
             run(c, "legal_settings.update", %{"page" => %{"theme" => theme}})

    assert %{"accent" => "#1d4ed8", "logo" => "/api/v1/icons/" <> file} = stored
    refute is_map_key(stored, "logo_data")
    assert {:ok, _, "image/svg+xml"} = Ket.Icons.fetch(file)

    assert {:error, %{code: :invalid_input}} =
             run(c, "legal_settings.update", %{
               "page" => %{"theme" => %{"logo_data" => "bm90IGFuIGltYWdl"}}
             })
  end

  test "facts: snapshot and what changed since a document", c do
    assert {:ok, %{facts: f}} = run(c, "legal_facts.get")
    assert f["env"]["slug"] == "production"
    assert f["toms"] != [] and f["retention"] != [] and f["purposes"] != []
    refute inspect(f["toms"], limit: :infinity, printable_limit: :infinity) =~ "`"

    company(c)

    {:ok, %{id: id}} =
      run(c, "legal_documents.create", %{"template" => "ket-subprocessors", "render" => true})

    assert {:ok, %{changes: []}} = run(c, "legal_facts.diff", %{"document_id" => id})

    Repo.update_all(from(v in DocumentVersion, where: v.document_id == ^id),
      set: [facts: Map.put(f, "purposes", [])]
    )

    assert {:ok, %{changes: changes}} = run(c, "legal_facts.diff", %{"document_id" => id})
    assert Enum.any?(changes, &(&1.section == "purposes" and &1.change == "added"))
  end

  test "facts name each recipient by its own host and leave the install itself out", c do
    provider = fn slug, name, url ->
      Repo.insert!(%ProviderRow{
        org_id: c.org.id,
        slug: slug,
        name: name,
        base_url: url,
        api_type: :openai
      })
    end

    endpoint = fn url ->
      Repo.insert!(%Endpoint{org_id: c.org.id, url: url, events: ["dsr.completed"], secret: "s"})
    end

    provider.("oa", "Main", "https://api.openai.com/v1")
    provider.("ds", "DeepSeek", "https://api.deepseek.com/v1")
    provider.("local", "Ollama", "http://ollama:11434/v1")
    endpoint.("https://a.example.com/x")

    assert {:ok, %{facts: old}} = run(c, "legal_facts.get")

    assert for(%{"category" => "ai_provider"} = s <- old["subprocessors"], do: s["name"]) ==
             ["DeepSeek", "OpenAI"]

    endpoint.("https://b.example.com/x")
    assert {:ok, %{facts: new}} = run(c, "legal_facts.get")

    assert [%{change: "added", item: "webhook: Webhook endpoint (b.example.com)"}] =
             Legal.Facts.diff(old, new)
  end

  test "repo templates: a push checks them, documents use the commit each environment has deployed",
       c do
    push = fn env, files ->
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.p,
        branch: "env/" <> env,
        message: "legal",
        files: for({path, text} <- files, do: %{path: path, content: text})
      })
    end

    assert {:error, %{message: m}} = push.("dev", [{"legal/order.md", "{{ party.nope }}"}])
    assert m =~ "legal/order.md" and m =~ "party.nope"
    assert {:error, %{message: m}} = push.("dev", [{"legal/ket-dpa.md", "x"}])
    assert m =~ "Ket's own"

    assert {:ok, _} = push.("dev", [{"legal/order.md", "---\nname: Order form\n---\nfirst"}])

    assert {:ok, _} =
             push.("production", [{"legal/order.md", "---\nname: Order form\n---\nfirst"}])

    assert {:ok, _} = push.("dev", [{"legal/order.md", "---\nname: Order form\n---\nsecond"}])

    assert {:ok, %{templates: [%{key: "order", name: "Order form", id: tid}]}} =
             run(c, "legal_templates.list", %{"source" => "repo"})

    p = party(c)

    for {env, text} <- [{"production", "first"}, {"dev", "second"}] do
      in_ = %{"template" => "order", "party_id" => p.id, "env_id" => env, "render" => true}
      assert {:ok, %{id: id}} = run(c, "legal_documents.create", in_)
      assert {:ok, %{markdown: ^text}} = run(c, "legal_documents.get", %{"id" => id})
      d = Repo.get!(Document, id)

      sha = Store.ref(Store.get_repo(c.p), GitDeploy.deployed_ref(env)).sha
      v = Repo.get_by!(TemplateVersion, template_id: tid, version: d.template_version)
      assert v.content["locales"]["en"]["body"] == text
      if env == "dev", do: assert(v.commit == Base.encode16(sha, case: :lower))
    end

    # the shared row shows the production file, whichever environment deployed or rendered last
    assert {:ok, _} = push.("dev", [{"legal/order.md", "---\nname: Draft form\n---\nthird"}])

    assert {:ok, %{name: "Order form", version: 1, content: content}} =
             run(c, "legal_templates.get", %{"id" => "order"})

    assert content["locales"]["en"]["body"] == "first"

    # deployed: neither edited nor deleted in Ket, and its key is taken
    assert {:error, %{message: m}} =
             run(c, "legal_templates.update", %{"id" => "order", "name" => "x"})

    assert m =~ "legal/order.md"
    assert {:error, %{message: m}} = run(c, "legal_templates.delete", %{"id" => "order"})
    assert m =~ "still deployed"
    nda(c, "x")
    assert {:error, %{message: m}} = push.("dev", [{"legal/nda.md", "x"}])
    assert m =~ "stored in Ket"
  end

  test "scripts: utils.legal needs the capability and cannot do more than write", c do
    assert Capabilities.grants(%{"legal" => "write"}) == ["legal:write"]
    assert {:ok, _} = Capabilities.validate(%{"legal" => "read"})
    assert {:ok, {"legal:write", _}} = Catalog.fetch("legal_documents.create")
    refute "legal_documents.archive" in Catalog.names()

    call = %{
      env_id: c.envs["dev"].id,
      project_id: c.p,
      org_id: c.org.id,
      scv_id: Ket.ID.generate("scv"),
      capabilities: ["legal:write"]
    }

    # without env_id a script's document reads the facts of its own environment
    assert {:ok, %{document: d}} =
             Dispatch.run_op("legal_documents.create", call, %{"template" => "ket-ropa"})

    assert d.env_id == c.envs["dev"].id

    assert {:ok, %{documents: [_]}} =
             Dispatch.run_op("legal_documents.list", %{call | capabilities: ["legal:read"]}, %{})

    assert {:error, %{code: :forbidden}} =
             Dispatch.run_op("legal_documents.create", %{call | capabilities: ["legal:read"]}, %{
               "template" => "ket-ropa"
             })
  end

  test "rewrap moves parties and texts to the new key; files stay readable", c do
    company(c)
    in_ = %{"template" => "ket-dpa", "party" => @party, "render" => true}
    {:ok, %{id: id}} = run(c, "legal_documents.create", in_)
    old = Application.get_env(:ket, Vault)[:keys]
    Application.put_env(:ket, Vault, keys: [{"k2", :binary.copy(<<7>>, 32)} | old])

    assert Enum.any?(Sealed.kids(), &(&1.kid == "test" and not &1.current))
    assert Sealed.rewrap() == %{rewrapped: 2, failed: 0, remaining: 0}
    assert Enum.all?(Sealed.kids(), & &1.current)

    Application.put_env(:ket, Vault, keys: [{"k2", :binary.copy(<<7>>, 32)}])
    assert {:ok, %{markdown: md}} = run(c, "legal_documents.get", %{"id" => id})
    assert md =~ "Max Muster"
    assert {:ok, %{data: _}} = run(c, "legal_documents.download", %{"id" => id, "inline" => true})

    # the key is gone: an error that says so
    Application.put_env(:ket, Vault, keys: old)

    assert {:error, %{code: :unavailable, message: m}} =
             run(c, "legal_documents.get", %{"id" => id})

    assert m =~ "KET_ENCRYPTION_KEYS"
  end

  test "renewal reminders fire once, when the day has come", c do
    company(c)
    today = ~D[2027-01-10]

    in_ = %{
      "template" => "ket-subprocessors",
      "expires_at" => "2027-01-31",
      "renewal_days" => 14,
      "render" => true
    }

    {:ok, %{id: id}} = run(c, "legal_documents.create", in_)
    assert Legal.Documents.renewals(today) == []
    # a reminder that could not be enqueued is still due
    assert_raise RuntimeError, fn ->
      Legal.Documents.renewals(~D[2027-01-17], fn _ -> raise "down" end)
    end

    assert [%{id: ^id} = d] = Legal.Documents.renewals(~D[2027-01-17])
    assert Legal.Documents.renewals(~D[2027-01-18]) == []
    refute Map.has_key?(Legal.event(d), :vars)

    # a new date arms it again
    {:ok, _} = run(c, "legal_documents.update", %{"id" => id, "expires_at" => "2027-06-30"})
    {:ok, _} = run(c, "legal_documents.render", %{"id" => id})
    assert [_] = Legal.Documents.renewals(~D[2027-06-20])
    assert Legal.remind(~D[2027-06-21]) == :ok
  end

  test "built-in items keep the file format of repo templates" do
    assert Enum.all?(Builtin.all(), &(Source.digest(&1.content) == &1.digest))
  end
end
