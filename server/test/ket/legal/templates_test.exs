defmodule Ket.Legal.TemplatesTest do
  # The template language of legal documents (22 §12.1): the built-in texts against a fixture facts snapshot (goldens,
  # KET_GOLDEN_UPDATE=1 writes them), lint errors, escaping of values, the repo file format and the Markdown subset.
  use ExUnit.Case, async: true

  alias Ket.Legal.{Builtin, Markdown, Party, Render, Settings, Source}

  @here Path.expand(".", __DIR__)
  @facts [@here, "fixtures/facts.json"] |> Path.join() |> File.read!() |> Jason.decode!()

  @company %{
    "legal_name" => "Acme Ltd",
    "address" => "1 Main Street\nDublin 1, Ireland",
    "registration_number" => "123456",
    "email" => "hello@acme.example",
    "privacy_email" => "privacy@acme.example",
    "governing_law" => "the law of Ireland",
    "signatory_name" => "Ada Owner",
    "signatory_title" => "Director"
  }

  @party %Party{
    legal_name: "Example [GmbH] *& Co*",
    address: "Beispielstr. 1\n10115 Berlin",
    country: "DE",
    registration_number: "HRB 1",
    people: %{
      "signatory" => %{"name" => "Max Muster", "title" => "CEO", "email" => "max@example.com"},
      "contacts" => [%{"name" => "Eva Beispiel", "email" => "eva@example.com"}]
    }
  }

  defp ctx(over \\ %{}) do
    Map.merge(
      %{
        company: @company,
        party: @party,
        facts: @facts,
        vars: %{},
        doc: %{
          "number" => "DOC-2026-0001",
          "title" => "Test document",
          "version" => 1,
          "locale" => "en",
          "date" => "2026-12-10",
          "effective_at" => "2027-01-01"
        }
      },
      over
    )
  end

  defp content(body, over \\ %{}) do
    Map.merge(
      %{
        "default_locale" => "en",
        "locales" => %{"en" => %{"title" => "T", "body" => body}},
        "vars_schema" => %{},
        "filled_by" => %{}
      },
      over
    )
  end

  defp vars(props), do: %{"vars_schema" => %{"type" => "object", "properties" => props}}

  defp fill(body, over \\ %{}, ctx_over \\ %{}) do
    c = content(body, over)
    :ok = Render.check(c, "custom", "customer")
    Render.fill(body, Render.data(c, ctx(ctx_over)), "en")
  end

  defp errors(body, over \\ %{}, type \\ "custom", audience \\ "customer") do
    assert {:error, %{code: :invalid_input, details: %{errors: errors}}} =
             Render.check(content(body, over), type, audience)

    Enum.map_join(errors, "\n", & &1.message)
  end

  defp golden(name, text) do
    path = Path.join([@here, "golden", name])

    if System.get_env("KET_GOLDEN_UPDATE") == "1" do
      File.write!(path, text)
    else
      assert File.read!(path) == text, "differs from golden #{path}"
    end
  end

  describe "built-in templates" do
    test "one per type, each valid and marked as not legal advice" do
      items = Builtin.all()

      assert Enum.map(items, & &1.key) ==
               ~w(ket-baa ket-cookie-policy ket-dpa ket-privacy-policy ket-ropa ket-subprocessors ket-terms)

      assert Enum.sort(Enum.map(items, & &1.type)) ==
               ~w(baa cookie_policy dpa privacy_policy ropa subprocessors terms)

      for i <- items, {_, %{"body" => body}} <- i.content["locales"] do
        assert Render.check(i.content, i.type, i.audience) == :ok
        assert Render.check_vars(i.content, %{}) == :ok
        assert body =~ "not legal advice"
      end
    end

    test "render goldens per type and locale" do
      for i <- Builtin.all(),
          {locale, %{"title" => title, "body" => body}} <- i.content["locales"] do
        party = if i.audience == "customer", do: @party
        doc = Map.merge(ctx().doc, %{"title" => title, "type" => i.type, "locale" => locale})
        data = Render.data(i.content, ctx(%{party: party, doc: doc}))

        assert {:ok, md, []} = Render.fill(body, data, locale)
        blocks = Markdown.blocks(md)
        html = Markdown.html(blocks)

        refute html =~ "{{" or html =~ "{%" or html =~ "not legal advice"
        golden("#{i.key}.#{locale}.md", md)
        golden("#{i.key}.#{locale}.html", html)
      end
    end

    test "the optional parts of the DPA are left out" do
      %{content: c} = Enum.find(Builtin.all(), &(&1.key == "ket-dpa"))
      body = c["locales"]["en"]["body"]
      off = %{"include_scc" => false}
      facts = %{@facts | "subprocessors" => [], "infrastructure" => []}

      assert {:ok, md, []} =
               Render.fill(body, Render.data(c, ctx(%{vars: off, facts: facts})), "en")

      refute md =~ "Standard Contractual Clauses"
      refute md =~ "UK Addendum"
      assert md =~ "engages no Sub-processors"

      uk = %{"include_uk" => false}
      assert {:ok, md, []} = Render.fill(body, Render.data(c, ctx(%{vars: uk})), "en")
      assert md =~ "Clause 17" and md =~ "FDPIC"
      refute md =~ "UK Addendum"
    end
  end

  test "a hosted database or storage is a recipient: no text says there is none" do
    none = %{
      "ket-dpa" => "engages no Sub-processors",
      "ket-privacy-policy" => "do not share this data",
      "ket-ropa" => "| Sub-processors | none |",
      "ket-subprocessors" => "no sub-processors"
    }

    for %{key: key} = i <- Builtin.all(), text = none[key] do
      out = fn facts ->
        party = if i.audience == "customer", do: @party
        data = Render.data(i.content, ctx(%{party: party, facts: Map.merge(@facts, facts)}))
        {:ok, md, []} = Render.fill(i.content["locales"]["en"]["body"], data, "en")
        md
      end

      hosted = out.(%{"subprocessors" => []})
      assert hosted =~ "Object storage", key
      refute hosted =~ text, key
      # the public texts do not tell where the data lies
      assert hosted =~ "s3.eu-central-1.example" == key in ["ket-dpa", "ket-ropa"], key

      assert out.(%{"subprocessors" => [], "infrastructure" => []}) =~ text, key
    end
  end

  describe "check" do
    test "Liquid syntax, unknown names and unsupported tags" do
      assert errors("{% if vars.x %}open") =~ "if"
      assert errors("{{ owner.nope }}") =~ "owner.nope is not a company fact"
      assert errors("{{ party.nope }}") =~ "party.nope is not a party field"
      assert errors("{{ generated.nope }}") =~ "generated.nope is not a generated fact"
      assert errors("{{ user.email }}") =~ "user.email is unknown"
      assert errors("{{ vars.months }}") =~ "add months to the properties of vars_schema"
      assert errors("{{ party.legal_name }}", %{}, "terms", "public") =~ "has no party"
    end

    test "signature tags: roles, quotes, both sides, audience" do
      assert errors(~s({% signature "buyer" %})) =~ ~s("buyer" is not a signature role)
      assert errors("line\n{% signature party %}") =~ "line 2: write the tag as"
      assert errors(~s({% initials "party" %})) =~ ~s(needs a {% signature "party" %})
      assert errors(~s({% signature "owner" %}), %{}, "dpa") =~ ~s(add {% signature "party" %})
      assert errors(~s({% signature "owner" %}), %{}, "terms", "public") =~ "audience customer"

      both = ~s({% signature "owner" %}{% signature "party", "For the customer" %})
      assert Render.check(content(both), "dpa", "customer") == :ok
    end

    test "values from outside cannot be printed raw" do
      schema =
        Map.put(vars(%{"note" => %{"type" => "string"}}), "filled_by", %{"note" => "public"})

      assert errors("{{ vars.note | raw }}", schema) =~ "cannot be printed with raw"
      assert errors("{{ party.legal_name | raw }}") =~ "cannot be printed with raw"

      assert errors("{% for c in party.contacts %}{{ c.name | raw }}{% endfor %}") =~
               "cannot be printed with raw"

      assert Render.check(content("{{ owner.legal_name | raw }}"), "custom", "customer") == :ok
    end

    test "shape, locales, vars_schema and filled_by" do
      assert errors(" ") =~ "the body is empty"
      assert errors("x", %{"default_locale" => "de"}) =~ ~s("de" has no title and body)
      assert errors("x", %{"vars_schema" => %{"$ref" => "x"}}) =~ "vars_schema"
      assert errors("x", %{"filled_by" => %{"a" => "party"}}) =~ "filled_by names a"

      wrong = Map.put(vars(%{"a" => %{}}), "filled_by", %{"a" => "nobody"})
      assert errors("x", wrong) =~ "filled_by.a is owner, party or public"
    end

    test "vars against the schema" do
      c = content("x", vars(%{"months" => %{"type" => "integer", "minimum" => 1}}))
      required = put_in(c, ["vars_schema", "required"], ["months"])

      assert Render.check_vars(c, %{"months" => 3}) == :ok
      assert {:error, %{message: m}} = Render.check_vars(c, %{"months" => 0})
      assert m =~ "vars.months"
      assert {:error, %{message: m}} = Render.check_vars(c, %{"mnths" => 3})
      assert m =~ "it has: months"
      assert {:error, _} = Render.check_vars(required, %{})
      assert Render.check_vars(required, %{}, partial: true) == :ok
    end
  end

  describe "fill" do
    test "values are text: no markup, no tags, no signature boxes, no hidden text" do
      evil = %Party{
        legal_name:
          ~s|<!-- *x* {% signature "owner" %} {{ owner.email }} [a](https://evil.example)|,
        address: "- item\n# head\n| cell |",
        people: %{}
      }

      assert {:ok, md, []} =
               fill(
                 "**{{ party.legal_name }}** END\n\n{{ party.address }}\n\n| A |\n|---|\n| {{ party.address }} |\n",
                 %{},
                 %{party: evil}
               )

      blocks = Markdown.blocks(md)
      html = Markdown.html(blocks)

      assert html =~ ~s(&lt;!-- *x* {% signature &quot;owner&quot; %})
      assert html =~ "END"
      refute html =~ "<a " or html =~ "ket-field" or html =~ "<h1>" or html =~ "<li>"
      assert html =~ "- item<br># head<br>| cell |"
      assert [_, _, %{t: "tb", rows: [[_]]}] = blocks
    end

    test "an empty variable is reported by name unless it has a default or is guarded" do
      assert {:ok, md, ["party.vat_number"]} = fill("VAT {{ party.vat_number }}")
      assert md == "VAT \\[party.vat_number\\]"

      assert {:ok, "VAT none", []} = fill(~s(VAT {{ party.vat_number | default: "none" }}))

      assert {:ok, "", []} =
               fill("{% if party.vat_number %}VAT {{ party.vat_number }}{% endif %}")

      # the fallback may be empty too
      assert {:ok, _, ["owner.dpo_email"]} =
               fill("{{ owner.dpo_email | default: owner.vat_number }}")

      assert {:ok, "hello@acme.example", []} =
               fill("{{ owner.dpo_email | default: owner.email }}")
    end

    test "only a value that starts like a list item is escaped; comments and gaps are dropped" do
      f = fn address ->
        fill("{{ party.address }}", %{}, %{party: %{@party | address: address}})
      end

      for {v, md} <- [
            {"2026-12-10", "2026-12-10"},
            {"1. x", "1\\. x"},
            {"- x", "\\- x"},
            {"(a) x", "\\(a) x"},
            {"-5", "-5"}
          ] do
        assert f.(v) == {:ok, md, []}
        assert [%{t: "p", r: [%{s: ^v}]}] = Markdown.blocks(md)
      end

      assert {:ok, "a\n\nb", []} =
               fill(
                 "<!-- {{ nope }}\n{% signature %} -->a\n{% if party.website %}\nx\n{% endif %}\n\n\nb\n"
               )
    end

    test "defaults of vars_schema apply; signature tags pass through" do
      schema = vars(%{"months" => %{"type" => "integer", "default" => 12}})
      assert {:ok, "12 months", []} = fill("{{ vars.months }} months", schema)

      assert {:ok, "3 months", []} =
               fill("{{ vars.months }} months", schema, %{vars: %{"months" => 3}})

      tag = ~s({% signature "party", "Sign here" %})
      assert {:ok, ^tag, []} = fill(tag)
      assert [%{r: [%{f: "signature", w: "party", l: "Sign here"}]}] = Markdown.blocks(tag)
    end
  end

  describe "source files" do
    test "front matter, locales and vars" do
      files = %{
        "nda.md" => "---\nname: Mutual NDA\ntitle: \"NDA\"\ntype: custom\n---\n# NDA\r\n",
        "nda.de.md" => "---\ntitle: Geheimhaltung\n---\n# NDA\n",
        "nda.json" =>
          ~s({"vars_schema": {"type": "object", "properties": {"m": {}}}, "filled_by": {"m": "party"}}),
        "README.txt" => "not a template"
      }

      assert {:ok, [i]} = Source.parse(files)
      assert %{key: "nda", name: "Mutual NDA", type: "custom", audience: "customer"} = i
      assert i.content["locales"]["en"] == %{"title" => "NDA", "body" => "# NDA\n"}
      assert i.content["locales"]["de"]["title"] == "Geheimhaltung"
      assert i.content["filled_by"] == %{"m" => "party"}
      assert {:ok, [%{digest: d}]} = Source.parse(files)
      assert d == i.digest

      assert {:error, {"nda.json", _}} = Source.parse(%{files | "nda.json" => "[]"})
      assert {:error, {"nda.md", m}} = Source.parse(%{"nda.md" => "---\ntype: contract\n---\nx"})
      assert m =~ "type contract is unknown"
      assert {:error, {_, m}} = Source.parse(%{"nda.de.md" => "x"})
      assert m =~ "needs nda.md"
    end
  end

  describe "markdown" do
    test "blocks" do
      md = """
      # Title #

      One *i* **b** `c` [l](https://a.example/x_y) <mailto:a@b.example>
      two\\
      three

      1. first
         - (a) nested

         more
      2. second

      (a) alpha
      (b) beta

      > quoted

      | A | B |
      |:-:|--:|
      | 1 \\| 2 | |

      <!-- gone
      -->
      ---
      <!-- pagebreak -->
      snake_case_name 2 * 3 * 4
      """

      html = md |> Markdown.blocks() |> Markdown.html()

      assert html =~ "<h1>Title</h1>"
      assert html =~ ~s(<em>i</em> <strong>b</strong> c <a href="https://a.example/x_y")

      assert html =~
               ~s(<a href="mailto:a@b.example" rel="noopener noreferrer">a@b.example</a> two<br>three)

      assert html =~ ~s(<ol start="1"><li>first<ul><li>)
      assert html =~ "<blockquote><p>quoted</p></blockquote>"
      assert html =~ ~s(<td align="center">1 | 2</td><td align="right"></td>)
      assert html =~ ~s(<hr>\n<hr class="ket-pagebreak">)
      assert html =~ "snake_case_name 2 * 3 * 4"
      refute html =~ "gone"
    end

    test "links with other schemes and HTML stay text" do
      html = "[x](javascript:alert) <script>a</script>" |> Markdown.blocks() |> Markdown.html()
      assert html == "<p>x &lt;script&gt;a&lt;/script&gt;</p>\n"
    end
  end

  test "settings keys are unique and locales are checked" do
    assert Enum.uniq(Settings.keys()) == Settings.keys()
    assert Settings.locale?("pt-BR") and not Settings.locale?("../en")
  end
end
