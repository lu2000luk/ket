defmodule Ket.Legal.HelperTest do
  # The parts of the legal helper that need no model (22 §17, #429): the DOCX reader and the comparison with the facts.
  use ExUnit.Case, async: true

  alias Ket.Legal.{Consistency, Docx}

  @limit 1_048_576

  defp docx(body, extra) do
    files = [{~c"word/document.xml", "<w:document><w:body>#{body}</w:body></w:document>"} | extra]
    {:ok, {_, bytes}} = :zip.create(~c"x.docx", files, [:memory])
    bytes
  end

  describe "docx" do
    test "tracked changes, moves, comments, tables and entities" do
      body = """
      <w:p><w:pPr><w:rPr><w:ins w:id="9"/></w:rPr></w:pPr><w:r><w:t>Fees &amp; costs&#8364;</w:t><w:tab/><w:t>x</w:t></w:r></w:p>
      <w:p><w:r><w:t xml:space="preserve">Pay in </w:t></w:r><w:del w:id="1"><w:r><w:delText>30</w:delText></w:r></w:del>
      <w:del w:id="2"><w:r><w:delText> days</w:delText></w:r></w:del><w:ins w:id="3"><w:r><w:t>90 days</w:t></w:r></w:ins>
      <w:r><w:commentReference w:id="4"/></w:r></w:p>
      <w:tbl><w:tr><w:tc><w:p><w:r><w:t>A</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>B</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
      <w:p><w:moveFrom w:id="5"><w:r><w:t>moved</w:t></w:r></w:moveFrom></w:p>
      """

      comments =
        {~c"word/comments.xml",
         ~s(<w:comments><w:comment w:id="4" w:author="C"><w:p><w:r><w:t>Policy [7]</w:t></w:r></w:p></w:comment></w:comments>)}

      assert {:ok, %{text: text, revisions: 4, warnings: []}} =
               Docx.text(docx(body, [comments]), @limit)

      assert text =~ "Fees & costs€ x"
      assert text =~ "[-30"
      assert text =~ "{+90 days+}[comment: Policy [7"
      assert text =~ "A | B |"
      assert text =~ "[-moved-]"
      assert Docx.clean(text) =~ "Pay in 90 days"
      refute Docx.clean(text) =~ "moved"
      assert Docx.original(text) =~ "Pay in 30"
      refute Docx.original(text) =~ "90"
    end

    test "anything else is an error, not a crash" do
      assert {:error, "the file is not a readable DOCX" <> _} = Docx.text("PK nonsense", @limit)
      {:ok, {_, zip}} = :zip.create(~c"x.zip", [{~c"a.txt", "x"}], [:memory])
      assert {:error, "the file has no word/document.xml" <> _} = Docx.text(zip, @limit)
    end

    test "footnotes and endnotes are read at their place, once" do
      body =
        ~s(<w:p><w:r><w:t>Liability</w:t></w:r><w:r><w:footnoteReference w:id="2"/></w:r></w:p>) <>
          ~s(<w:p><w:r><w:t>Term</w:t><w:endnoteReference w:id="2"/><w:footnoteReference w:id="2"/></w:r></w:p>)

      foot =
        ~s(<w:footnotes><w:footnote w:type="separator" w:id="-1"><w:p/></w:footnote><w:footnote w:id="2"><w:p><w:r>) <>
          ~s(<w:t>Cap: </w:t></w:r><w:ins w:id="1"><w:r><w:t>none</w:t></w:r></w:ins></w:p></w:footnote></w:footnotes>)

      ends =
        ~s(<w:endnotes><w:endnote w:id="2"><w:p><w:r><w:t>Two years</w:t></w:r></w:p></w:endnote></w:endnotes>)

      file = docx(body, [{~c"word/footnotes.xml", foot}, {~c"word/endnotes.xml", ends}])
      assert {:ok, %{text: text, revisions: 1}} = Docx.text(file, @limit)
      assert text == "Liability[footnote: Cap: {+none+}]\n\nTerm[endnote: Two years]"
    end

    test "what is not in the text is named" do
      header = "<w:hdr><w:p><w:r><w:t>Clause 9 is void</w:t></w:r></w:p></w:hdr>"

      file =
        docx("<w:p><w:r><w:t>x</w:t></w:r></w:p>", [
          {~c"word/header1.xml", header},
          {~c"word/header2.xml", header},
          {~c"word/footer1.xml", "<w:ftr><w:p/></w:ftr>"},
          {~c"word/numbering.xml", "<w:numbering/>"},
          {~c"word/diagrams/data1.xml", "<x/>"}
        ])

      assert {:ok, %{text: "x", warnings: [margins, numbers, embedded]}} = Docx.text(file, @limit)
      assert margins =~ ~r/headers.*: "Clause 9 is void"\z/
      assert numbers =~ "clause numbers"
      assert embedded =~ "diagrams"
    end

    test "a text box is read once; CDATA is text" do
      box = fn t -> "<w:p><w:r><w:t>#{t}</w:t></w:r></w:p>" end

      body =
        "<mc:AlternateContent><mc:Choice>#{box.("a &gt; b")}</mc:Choice><mc:Fallback>#{box.("a &gt; b")}" <>
          "</mc:Fallback></mc:AlternateContent><!-- > -->#{box.("<![CDATA[<c>]]>")}"

      assert {:ok, %{text: "a > b\n\n<c>"}} = Docx.text(docx(body, []), @limit)
    end

    test "a part is unpacked up to the limit, whatever size the zip directory claims" do
      file = docx("<w:p><w:r><w:t>#{:binary.copy("a", 5 * @limit)}</w:t></w:r></w:p>", [])
      assert byte_size(file) < 100_000

      real =
        5 * @limit +
          byte_size("<w:document><w:body><w:p><w:r><w:t></w:t></w:r></w:p></w:body></w:document>")

      forged = :binary.replace(file, <<real::little-32>>, <<1000::little-32>>, [:global])
      assert forged != file
      {:ok, [_, {:zip_file, _, info, _, _, _}]} = :zip.list_dir(forged)
      assert elem(info, 1) == 1000

      assert {:error, :too_large} = Docx.text(forged, @limit)
      # the parts share the limit
      half = "<x>#{:binary.copy(" ", div(@limit, 2))}</x>"
      parts = [{~c"word/header1.xml", half}, {~c"word/header2.xml", half}]
      assert {:error, :too_large} = Docx.text(docx("", parts), @limit)
    end

    test "marks nobody closes stay text" do
      open = String.duplicate("[-{+[comment: ", 50_000)
      assert Docx.clean(open) == String.duplicate("[comment: ", 50_000)
      assert Docx.original(open) == Docx.clean(open)
    end
  end

  describe "consistency" do
    @facts %{
      "env" => %{"name" => "Production"},
      "subprocessors" => [
        %{
          "name" => "OpenAI",
          "category" => "ai_provider",
          "host" => "api.openai.com",
          "location" => "US"
        },
        %{"name" => "Acme_Mail", "category" => "email", "host" => nil, "location" => "EU"}
      ],
      "infrastructure" => [
        %{
          "name" => "PostgreSQL",
          "category" => "infrastructure",
          "host" => "db.example.com",
          "location" => nil
        }
      ],
      "transfers" => [%{"name" => "OpenAI", "country" => "US", "safeguard" => "not recorded"}],
      "retention" => [
        %{"label" => "feedback you send", "category" => "feedback sent by users", "days" => 90},
        %{
          "label" => "crash and error reports",
          "category" => "crash and error reports",
          "days" => nil
        }
      ],
      "purposes" => [%{"key" => "analytics", "name" => "Analytics"}]
    }

    @good """
    We use OpenAI and Acme\\_Mail; data is stored at db.example.com.

    | feedback you send | 90 days |
    | crash and error reports | until deleted |
    """

    defp kinds(text, facts, opts),
      do: for(f <- Consistency.check(text, facts, opts), do: {f.kind, f.item})

    test "a text that matches has only what the owner did not record" do
      assert kinds(@good, @facts,
               type: "privacy_policy",
               legal_bases: %{"analytics" => "consent"}
             ) ==
               [{"transfer_without_safeguard", "OpenAI"}, {"missing_location", "PostgreSQL"}]
    end

    test "missing and removed recipients, other periods, open legal bases; worst first" do
      text = "We use OldCRM. openairlines is a customer.\n\n- feedback you send: 30 days\n"
      old = %{"subprocessors" => [%{"name" => "OldCRM"}]}
      found = Consistency.check(text, @facts, type: "privacy_policy", old: old)

      assert Enum.map(found, & &1.severity) ==
               Enum.sort_by(Enum.map(found, & &1.severity), &Consistency.rank/1)

      by = Map.new(found, &{{&1.kind, &1.item}, &1})
      assert by[{"missing_recipient", "OpenAI"}].message =~ "names no AI provider"
      assert by[{"missing_recipient", "Acme_Mail"}].severity == "high"
      assert by[{"missing_recipient", "PostgreSQL"}].severity == "medium"
      assert by[{"removed_recipient", "OldCRM"}]

      assert by[{"retention_differs", "feedback you send"}].quote ==
               "- feedback you send: 30 days"

      assert by[{"missing_legal_basis", "Analytics"}]
    end

    test "periods in any case and unit; one that cannot be read is said" do
      differs = fn line, days ->
        facts = %{
          "retention" => [%{"label" => "feedback you send", "category" => "f", "days" => days}]
        }

        for f <- Consistency.check(line, facts, type: "ropa"), f.kind =~ "retention", do: f.kind
      end

      for {period, days} <- [
            {"90 Days", 90},
            {"Until deleted", nil},
            {"12 months", 365},
            {"2 Years", 730},
            {"1,095 days", 1095},
            {"6 weeks", 42}
          ] do
        line = "| Feedback you send | #{period} |"
        assert differs.(line, days) == [], period
        assert differs.(line, 7) == ["retention_differs"], period
      end

      assert differs.("| feedback you send | as long as needed |", 90) == ["retention_unreadable"]
      # a list of data kinds promises no period, the table below it does
      assert differs.("- feedback you send", 90) == []

      assert differs.("- feedback you send: ratings\n- feedback you send: 30 days", 90) == [
               "retention_differs"
             ]
    end

    test "only the rules of the document's type apply" do
      assert Consistency.check("x", @facts, type: "terms") == []
      refute Enum.any?(kinds("x", @facts, type: "dpa"), &(elem(&1, 0) == "missing_legal_basis"))
    end
  end
end
