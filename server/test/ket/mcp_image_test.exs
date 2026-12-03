defmodule Ket.MCPImageTest do
  # 15 §6.7: an `insights_export` PNG (inline, ≤ 1 MiB) is an MCP image content block, so the model sees the chart
  use ExUnit.Case, async: true

  test "a small PNG file is an image block; its base64 leaves the text and structured content" do
    png = Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10>>)

    r =
      Ket.MCP.tool_result(
        {:ok, %{status: "done", name: "a.png", content_type: "image/png", content_base64: png}}
      )

    assert [
             %{"type" => "text", "text" => text},
             %{"type" => "image", "data" => ^png, "mimeType" => "image/png"}
           ] =
             r["content"]

    refute text =~ png

    assert r["structuredContent"] == %{
             "status" => "done",
             "name" => "a.png",
             "content_type" => "image/png"
           }
  end

  test "over 1 MiB, or not a PNG, the result stays text" do
    big = Base.encode64(:binary.copy("x", 1_100_000))

    for out <- [
          %{content_type: "image/png", content_base64: big},
          %{content_type: "text/csv", content_base64: Base.encode64("a,b")}
        ] do
      assert [%{"type" => "text"}] = Ket.MCP.tool_result({:ok, out})["content"]
    end
  end
end
