defmodule Ket.NativePdfTest do
  # `Ket.Native.pdf_text/3` (lopdf, the AI file-parser plugin's pdf-text engine, 04 §25.2) on a fixture PDF.
  use ExUnit.Case, async: true

  @pdf Path.expand("../fixtures/ai/plugins/hello.pdf", __DIR__)

  test "every page's text, pages counted" do
    assert {:ok, text, 2, 2, false} = Ket.Native.pdf_text(File.read!(@pdf), 10, 100_000)
    assert text =~ "Hello Ket PDF"
    assert text =~ "Second page"
  end

  test "page and size limits truncate" do
    assert {:ok, text, 2, 1, true} = Ket.Native.pdf_text(File.read!(@pdf), 1, 100_000)
    assert text =~ "Hello Ket PDF"
    refute text =~ "Second page"

    assert {:ok, "Hello", 2, 1, true} = Ket.Native.pdf_text(File.read!(@pdf), 10, 5)
  end

  test "not a PDF" do
    assert {:error, :bad_pdf} = Ket.Native.pdf_text("plain text", 10, 1000)
    assert {:error, :bad_pdf} = Ket.Native.pdf_text(<<>>, 10, 1000)
  end
end
