defmodule Ket.Legal.HelperTest do
  # The parts of the legal helper that need no model (22 §17, #429): the DOCX reader and the comparison with the facts.
  use ExUnit.Case, async: true

  alias Ket.Legal.{Consistency, Docx}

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

      assert {:ok, %{text: text, revisions: 4}} = Docx.text(docx(body, [comments]))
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
      assert {:error, "the file is not a readable DOCX" <> _} = Docx.text("PK nonsense")
      {:ok, {_, zip}} = :zip.create(~c"x.zip", [{~c"a.txt", "x"}], [:memory])
      assert {:error, "the file has no word/document.xml" <> _} = Docx.text(zip)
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

    test "only the rules of the document's type apply" do
      assert Consistency.check("x", @facts, type: "terms") == []
      refute Enum.any?(kinds("x", @facts, type: "dpa"), &(elem(&1, 0) == "missing_legal_basis"))
    end
  end
end
