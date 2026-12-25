defmodule Ket.MCP.ReferenceTest do
  # 08 §4.3: the committed REST and MCP references match the Op registry and the OpenAPI document
  use ExUnit.Case, async: true

  alias Ket.Docs
  alias Ket.MCP.{Reference, ReferenceData}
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

    for {p, t} <- pages,
        String.ends_with?(p, ".md"),
        do: assert(byte_size(t) <= 100 * 1024, "#{p} is over 100 KB")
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

  # reads and indexes every docs page: slow on a cold, busy machine
  @tag timeout: 300_000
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

  test "unplan/1 drops plan citations; generated pages carry none", %{outputs: outputs} do
    assert ReferenceData.unplan("Runs it (05 §8.4, OD-48).") == "Runs it."
    assert ReferenceData.unplan("a duration (01 §4.9: n × unit)") == "a duration (n × unit)"
    assert ReferenceData.unplan("(the subset, 05 §3) here") == "(the subset) here"
    assert ReferenceData.unplan("(02 §10.4, a threshold)") == "(a threshold)"
    assert ReferenceData.unplan("Runs\n(04 §2.1, §24), e.g.") == "Runs, e.g."
    assert ReferenceData.unplan("05 §8.2, by kind") == "By kind"
    assert ReferenceData.unplan("05 §11.6 spec") == "Spec"
    assert ReferenceData.unplan("(off by default,\nOD-69: x; 04 §9)") == "(off by default: x)"
    assert ReferenceData.unplan("its R-19 grants (AGPL §13 link)") == "its grants (AGPL §13 link)"

    assert ReferenceData.unplan([%{"description" => "a (01 §2)", "k" => "(01 §2)"}]) ==
             [%{"description" => "a", "k" => "(01 §2)"}]

    for {rel, text} <- outputs, Enum.any?(Reference.dirs(), &String.starts_with?(rel, &1)) do
      refute text =~ ~r/\b\d{2} §|\(§|\b(OD|ADR|R)-\d/u, "#{rel} still cites the plan"
    end
  end

  describe "site reference data (30 §5.2, #601)" do
    setup %{outputs: outputs} do
      %{files: Map.new(outputs)}
    end

    test "config.json has every env var with a type and a meaning; env-vars.md a row per var", %{
      files: files
    } do
      vars =
        files
        |> Map.fetch!("docs/reference/data/config.json")
        |> Jason.decode!()
        |> Map.fetch!("vars")

      by_name = Map.new(vars, &{&1["name"], &1})
      md = Map.fetch!(files, "docs/reference/env-vars.md")

      for name <- Ket.Config.env_vars() do
        v = Map.fetch!(by_name, name)
        assert v["type"] != "" and v["group"] != ""
        assert v["meaning"] != "", "#{name} has no comment in deploy/compose/.env.example"
        assert md =~ "<a id=\"#{String.downcase(name)}\"></a>`#{name}`"
      end

      assert %{"setting" => "live", "secret" => false} = by_name["KET_PUBLIC_URL"]
      assert %{"secret" => true, "required" => true} = by_name["KET_SECRET_KEY_BASE"]
      assert %{"type" => "enum", "default" => "clickhouse"} = by_name["KET_ANALYTICS_DB"]
      assert %{"required" => "when KET_ANALYTICS_DB=clickhouse"} = by_name["KET_CH_URL"]
      assert %{"compose_only" => true} = by_name["KET_HTTP_HOST_PORT"]
    end

    test "errors.md lists every code with its status and meaning", %{files: files} do
      md = Map.fetch!(files, "docs/reference/errors.md")

      for e <- Ket.Error.reference() do
        assert e.meaning, "Ket.Error has no meaning for #{e.code}"
        assert md =~ "`#{e.code}` | #{e.status} |"
      end
    end

    test "permissions.md lists every permission with the roles granting it", %{files: files} do
      md = Map.fetch!(files, "docs/reference/permissions.md")
      for p <- Ket.Authz.permissions(), do: assert(md =~ "`#{p}` |")

      assert md =~
               ~r/`flags:read` \|  \| `owner`, `admin`, `viewer`, `project_admin`, `developer`, `analyst` \| \d+ \|/

      assert md =~ ~r/`members:manage` \| yes \| `owner`, `admin` \|/
    end

    test "generated user text carries no pointers into docs/plan", %{files: files} do
      assert Ket.Docs.strip_plan_refs(
               "a (01 §13), b (plan 11 §12.4) c (OD-61, 04 §3.6) d (R-25) (kept)"
             ) ==
               "a, b c d (kept)"

      for f <- ["docs/reference/env-vars.md", "docs/reference/data/config.json"],
          do: refute(Map.fetch!(files, f) =~ ~r/\((plan )?\d\d §|\(OD-\d/u, f)

      refute Ket.Webhooks.reference_md() =~ ~r/\d\d §|OD-\d|\(\d\d\)/u
    end

    test "mcp.json holds every tool and goldens that Ket.MCP still answers", %{files: files} do
      data = files |> Map.fetch!("docs/reference/data/mcp.json") |> Jason.decode!()
      assert length(data["tools"]) == length(Catalog.tools())
      assert data["protocol_versions"] == Ket.MCP.supported()

      replies = Map.new(data["goldens"]["requests"], &{&1["name"], &1["response"]})

      for {name, ctx, req} <- ReferenceData.golden_requests() do
        {:reply, resp} = Ket.MCP.handle(req, ctx)
        assert Jason.decode!(Jason.encode!(resp)) == replies[name], "golden #{name} changed"
      end

      assert %{"error" => %{"code" => -32_602}} = replies["tools/call: unknown tool"]

      [ok | _] = data["goldens"]["results"]
      assert %{"isError" => false, "structuredContent" => %{"total" => 0}} = ok["result"]
    end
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
