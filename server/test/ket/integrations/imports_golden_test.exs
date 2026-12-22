defmodule Ket.Integrations.ImportsGoldenTest do
  # #243 (11 §8): the import reads and the source filter per analytics dialect, pinned in
  # test/support/golden/<dialect>/imports (KET_GOLDEN_UPDATE=1 rewrites them): the prefer_sdk lookup, the
  # imported_aggregates read (#242), and insights and web analytics counting one collector (12 §9.4: the AST's source,
  # or the env's primary analytics source).
  use ExUnit.Case, async: true

  alias Ket.Integrations.Imports.{Aggregates, Dedupe}
  alias Ket.Query
  alias Ket.Query.Validate
  alias Ket.Test.Golden

  @env "00000000-0000-0000-0000-0000000000e1"
  @opts [env_id: @env, now: ~U[2026-04-10 12:00:00Z]]
  @trends %{
    "kind" => "trends",
    "date_range" => %{"from" => "-7d"},
    "series" => [%{"event" => "$pageview"}]
  }

  test "prefer_sdk lookup" do
    from = ~U[2026-12-01 09:59:58.000Z]
    to = ~U[2026-12-01 10:00:02.000Z]

    Golden.check!("imports", :dedupe, fn ->
      [Dedupe.statement({@env, "ket"}, ["u1", "u2"], ["$pageview"], from, to)]
    end)
  end

  test "imported aggregates" do
    range = {~U[2026-12-21 10:20:00.000Z], ~U[2026-12-22 10:20:00.000Z]}

    for {name, metrics, opts} <- [
          {:totals, ["cap.solve_rate", "cap.avg_latency"], []},
          {:series, ["cap.country"],
           [
             interval: "day",
             group_by: ["country", "integration"],
             filters: %{"site_key" => ["k1"]}
           ]}
        ] do
      Golden.check!("imports", {:aggregates, name}, fn ->
        [Aggregates.statement({@env, "ket"}, metrics, range, opts)]
      end)
    end
  end

  test "what an overlapping poll already stored" do
    uuids = ["8a000000-0000-8000-8000-000000000001", "8a000000-0000-8000-8000-000000000002"]
    {from, to} = {~U[2026-12-01 09:55:00.000Z], ~U[2026-12-01 10:00:00.000Z]}

    Golden.check!("imports", :stored, fn ->
      [Dedupe.stored_statement({@env, "ket"}, uuids, from, to)]
    end)
  end

  test "source filters" do
    assert Validate.source_filters(nil, nil) == []
    assert Validate.source_filters("all", "sdk") == []
    assert [%{prop: "$source", value: "sdk"}] = Validate.source_filters(nil, "sdk")

    assert [%{prop: "$source", value: "import:posthog"}] =
             Validate.source_filters("import:posthog", "sdk")

    assert [%{prop: "$import_integration", value: "int_01h455vb4pex5vsknk084sn02q"}] =
             Validate.source_filters("int_01h455vb4pex5vsknk084sn02q", nil)
  end

  test "insights count the AST's source, else the env's primary source" do
    for {name, ast, opts} <- [
          {:explicit, Map.put(@trends, "source", "import:posthog"), []},
          {:primary, @trends, [primary_source: "sdk"]},
          {:override_all, Map.put(@trends, "source", "all"), [primary_source: "sdk"]},
          {:integration, Map.put(@trends, "source", "int_01h455vb4pex5vsknk084sn02q"), []}
        ] do
      {:ok, [c]} =
        Golden.check!("imports", {name, ast, opts}, fn -> Query.compile(ast, @opts ++ opts) end)

      case name do
        :override_all -> refute c.sql =~ ~r/\bsource\b/
        :integration -> assert "int_01h455vb4pex5vsknk084sn02q" in Map.values(c.params)
        _ -> assert c.sql =~ ~r/\bsource\b/
      end
    end
  end

  test "the source schema refuses anything else" do
    assert {:error, %Ket.Error{code: :invalid_input}} =
             Query.compile(Map.put(@trends, "source", "sdk' OR 1=1"), @opts)
  end
end
