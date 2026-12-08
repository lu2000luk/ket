defmodule Ket.Messaging.AudienceListsParseTest do
  # Audience list files (#417, 22 §4.2): encodings (UTF-8 with and without BOM, UTF-16 LE/BE, Latin-1), delimiter
  # sniffing, RFC 4180 quotes, header detection, an unclosed quote as one invalid row, XLSX through the exports
  # writer, and identifier normalization.
  use ExUnit.Case, async: true

  alias Ket.Exports.Xlsx
  alias Ket.Messaging.AudienceLists.Parse

  defp read!(bytes, opts \\ %{}) do
    {:ok, p} = Parse.read(bytes, opts)
    %{p | rows: Enum.to_list(p.rows)}
  end

  @csv "Email,Name\nada@example.com,Ada\nbob@example.com,Bob\n"

  test "UTF-8, with and without BOM" do
    for bytes <- [@csv, <<0xEF, 0xBB, 0xBF>> <> @csv] do
      p = read!(bytes)
      assert {p.format, p.encoding, p.delimiter, p.header} == {"csv", "utf-8", ",", true}
      assert p.columns == ["Email", "Name"]
      assert p.rows == [{2, ["ada@example.com", "Ada"]}, {3, ["bob@example.com", "Bob"]}]
    end
  end

  test "UTF-16 LE and BE by BOM, Latin-1 fallback" do
    text = "Email;Name\nzoë@example.com;Zoë\n"
    le = <<0xFF, 0xFE>> <> :unicode.characters_to_binary(text, :utf8, {:utf16, :little})
    be = <<0xFE, 0xFF>> <> :unicode.characters_to_binary(text, :utf8, {:utf16, :big})
    latin = :unicode.characters_to_binary(text, :utf8, :latin1)

    for {bytes, enc} <- [{le, "utf-16le"}, {be, "utf-16be"}, {latin, "latin-1"}] do
      p = read!(bytes)
      assert {p.encoding, p.delimiter} == {enc, ";"}
      assert p.rows == [{2, ["zoë@example.com", "Zoë"]}]
    end

    assert {:error, "the file is not valid UTF-8"} = Parse.read(latin, %{encoding: "utf-8"})
  end

  test "delimiters, quotes and line numbers" do
    assert read!("a\tb\n1\t2\n").delimiter == "\t"
    assert read!("a|b\n1|2\n").delimiter == "|"

    p = read!(~s(Email,Note\n"x@example.com","say ""hi"", then\nbye"\ny@example.com,plain\n))

    assert p.rows == [
             {2, ["x@example.com", ~s(say "hi", then\nbye)]},
             {4, ["y@example.com", "plain"]}
           ]

    # CRLF and blank lines
    assert read!("Email\r\n\r\na@example.com\r\n").rows == [{3, ["a@example.com"]}]
  end

  test "an unclosed quote ends the file as one invalid row" do
    p = read!(~s(Email,Name\na@example.com,A\n"b@example.com,B\nc@example.com,C\n))
    assert [{2, ["a@example.com", "A"]}, {3, [cell]}] = p.rows
    assert Parse.unclosed?([cell])
    assert {:unclosed, "b@example.com,B\nc@example.com,C\n"} = cell
  end

  test "header detection and override" do
    p = read!("a@example.com\nb@example.com\n", %{id_kind: "email"})
    assert {p.header, p.columns, length(p.rows)} == {false, ["column_1"], 2}

    p = read!("a@example.com\nb@example.com\n", %{header: true})
    assert {p.header, p.columns, length(p.rows)} == {true, ["a@example.com"], 1}

    assert Parse.column_index(["Email", "Name"], "name") == 1
    assert Parse.column_index(["Email"], "Phone") == nil
  end

  @tag :tmp_dir
  test "XLSX from the exports writer", %{tmp_dir: dir} do
    path = Path.join(dir, "list.xlsx")
    cols = [%{"name" => "Email", "type" => "text"}, %{"name" => "Score", "type" => "number"}]
    rows = [["ada@example.com", 3], ["bob@example.com", nil], ["carl@example.com", 7]]
    {:ok, _} = Xlsx.write(path, [{:table, "Members", cols, rows}], zone: "UTC")

    p = read!(File.read!(path))
    assert {p.format, p.header, p.columns} == {"xlsx", true, ["Email", "Score"]}

    assert Enum.map(p.rows, fn {_, [e | rest]} -> {e, List.first(rest)} end) ==
             [{"ada@example.com", "3"}, {"bob@example.com", nil}, {"carl@example.com", "7"}]

    assert Enum.map(p.rows, &elem(&1, 0)) == [2, 3, 4]
  end

  test "identifier normalization" do
    assert Parse.normalize("email", "  Ada@Example.COM ") == {:ok, "ada@example.com"}
    assert Parse.normalize("email", "not-an-email") == {:error, "invalid email"}
    assert Parse.normalize("phone", "+39 333 123 4567") == {:ok, "+393331234567"}
    assert Parse.normalize("phone", "0039 333 1234567") == {:ok, "+393331234567"}
    assert Parse.normalize("phone", "0333 1234567", "GB") == {:ok, "+443331234567"}
    assert {:error, _} = Parse.normalize("phone", "333 1234567")
    assert Parse.normalize("app_user_id", " u-1 ") == {:ok, "u-1"}
    assert {:error, "not a usr_ id"} = Parse.normalize("user_id", "u1")
    assert Parse.id_hash("a") == Base.encode16(:crypto.hash(:sha256, "a"), case: :lower)
  end
end
