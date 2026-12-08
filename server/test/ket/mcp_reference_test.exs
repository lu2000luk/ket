defmodule Ket.MCP.ReferenceTest do
  # 08 §4.3: the committed REST and MCP references match the Op registry and the OpenAPI document
  use ExUnit.Case, async: true

  alias Ket.Docs
  alias Ket.MCP.Reference
  alias Ket.Ops.Catalog

  @root Path.expand("../../..", __DIR__)

  setup_all do
    %{outputs: Reference.outputs(@root)}
  end

  test "the committed pages are current (run `mix ket.docs.gen`)", %{outputs: outputs} do
    for {rel, text} <- outputs do
      path = Path.join(@root, rel)
      assert File.exists?(path), "#{rel} is missing: run `mix ket.docs.gen`"
      assert File.read!(path) == text, "#{rel} is stale: run `mix ket.docs.gen`"
    end

    want = MapSet.new(outputs, &elem(&1, 0))

    extra =
      for dir <- Reference.dirs(),
          abs <- Path.wildcard(Path.join([@root, dir, "**/*.md"])),
          rel = Path.relative_to(abs, @root),
          not MapSet.member?(want, rel),
          do: rel

    assert extra == [], "stale pages (run `mix ket.docs.gen`): #{Enum.join(extra, ", ")}"
  end

  test "every Op has a REST page and every MCP tool a section; pages stay under 100 KB", %{
    outputs: outputs
  } do
    pages = Map.new(outputs)

    for op <- Ket.Ops.all() do
      assert Enum.any?(Map.keys(pages), &String.ends_with?(&1, "/#{op.name}.md")),
             "no REST page for #{op.name}"
    end

    mcp = for {p, t} <- pages, String.starts_with?(p, "docs/reference/mcp/"), into: "", do: t

    for t <- Catalog.tools(), do: assert(mcp =~ "### `#{t["name"]}`")

    for {p, t} <- pages, do: assert(byte_size(t) <= 100 * 1024, "#{p} is over 100 KB")
  end

  test "an Op page links its MCP tool and shows permission, parameters and an example", %{
    outputs: outputs
  } do
    page = outputs |> Map.new() |> Map.fetch!("docs/reference/api/flags/flags.list.md")
    assert page =~ "# `flags.list`"
    assert page =~ "| Permission | `flags:read` |"
    assert page =~ "[`flags_list`](../../mcp/flags.md#flags_list)"
    assert page =~ "| `env_id` | path |"
    assert page =~ "## Example"
  end

  test "the docs Ops read the generated Op pages but neither search nor list them" do
    assert {:ok, page} = Docs.read("reference/api/flags/flags.list.md")
    assert page =~ "flags_list"
    assert {:ok, _} = Docs.read("reference/mcp/README.md")
    refute Enum.any?(Docs.files(), fn {p, _} -> p =~ ~r{^reference/(api|mcp)/} end)

    refute Enum.any?(
             Docs.search("flags list environment", 50),
             &(&1.path =~ ~r{^reference/(api|mcp)/})
           )

    assert Enum.any?(Docs.files(), fn {p, _} -> p == "reference/scripts/README.md" end)
  end

  test "schema types" do
    assert Reference.type(%{"type" => "string", "format" => "date-time"}) == "string (date-time)"
    assert Reference.type(%{"type" => ["integer", "null"]}) == "integer | null"

    assert Reference.type(%{
             "type" => "array",
             "items" => %{"$ref" => "#/components/schemas/Flag"}
           }) ==
             "Flag[]"

    assert Reference.type(%{"enum" => ["a", "b"], "nullable" => true}) == ~s("a" | "b" | null)
    assert Reference.type(%{}) == "any"
  end
end
