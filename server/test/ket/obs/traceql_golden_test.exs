defmodule Ket.Obs.TraceQLGoldenTest do
  # #403 (21 §5.3.2, 11 §8): the SQL every TraceQL construct of the subset compiles to, per analytics dialect, pinned
  # in test/support/golden/<dialect>/obs (KET_GOLDEN_UPDATE=1 rewrites them). Doris has no server in the tests
  # (R-25): its goldens and the Compat check are its proof; ClickHouse and DuckDB also run them in KetWeb.ObsTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.TraceQL.{Compile, Parser}
  alias Ket.Test.Golden
  alias Ket.Test.TraceQLCases, as: Cases

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @window %{from: ~U[2026-11-01 10:00:00Z], to: ~U[2026-11-01 12:00:00Z]}
  @tids ["5b8efff798038103d269b633813fc60c"]

  defp check(name, fun) do
    Golden.check!("obs", name, fn -> List.wrap(fun.()) end)

    for stmt <- Analytics.with_backend(:doris, fn -> List.wrap(fun.()) end) do
      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), stmt.sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end
  end

  defp plan(q, opts \\ []) do
    {:ok, ast} = Parser.parse(q)
    {:ok, plan} = Compile.plan(ast, opts)
    plan
  end

  test "search: candidates and spans of every construct" do
    for q <- Cases.search() do
      check({:search, q}, fn ->
        p = plan(q)

        [
          Compile.statement(:candidates, @ed, {p, @window, 20}),
          Compile.statement(:spans, @ed, {p, @window, @tids, 1000})
        ]
      end)
    end
  end

  test "metrics: every function, with and without by()" do
    for q <- Cases.metrics() do
      check({:metrics, q}, fn ->
        Compile.statement(:metrics, @ed, {plan(q), @window, 60_000, 50_000})
      end)
    end
  end

  test "summaries, tags and tag values" do
    check(:summaries, fn -> Compile.statement(:summaries, @ed, {@window, @tids}) end)
    check({:tags, :span}, fn -> Compile.statement(:tags, @ed, {:span, @window}) end)
    check({:tags, :resource}, fn -> Compile.statement(:tags, @ed, {:resource, @window}) end)

    for field <- [
          {:intrinsic, :service},
          {:intrinsic, :name},
          {:intrinsic, :root_name},
          {:attr, :span, "http.request.method"}
        ] do
      check({:tag_values, field}, fn ->
        Compile.statement(:tag_values, @ed, {field, nil, @window})
      end)
    end

    check({:tag_values, :filtered}, fn ->
      p = plan(~s({ resource.service.name = "checkout" && kind = server }))
      Compile.statement(:tag_values, @ed, {{:intrinsic, :name}, p, @window})
    end)
  end

  test "a filter on a masked key is forbidden" do
    {:ok, ast} = Parser.parse(~s({ span.enduser.id = "u" }))

    assert {:error, %Ket.Error{code: :forbidden}} =
             Compile.plan(ast, masked: MapSet.new(["enduser.id"]))

    assert {:ok, _} = Compile.plan(ast, masked: MapSet.new())
  end

  test "metrics by() and aggregate stages on a masked key are forbidden" do
    masked = MapSet.new(["user.email"])

    for q <- [
          "{ } | count_over_time() by (span.user.email)",
          "{ } | max_over_time(span.user.email)",
          "{ } | max(span.user.email) > 3",
          "({ } | avg(span.user.email) > 1) && { }"
        ] do
      {:ok, ast} = Parser.parse(q)
      assert {:error, %Ket.Error{code: :forbidden}} = Compile.plan(ast, masked: masked), q
      assert {:ok, _} = Compile.plan(ast, masked: MapSet.new()), q
    end

    {:ok, ast} = Parser.parse("{ } | select(span.user.email)")
    assert {:ok, _} = Compile.plan(ast, masked: masked)
  end

  test "regexes are anchored and lookaround is refused" do
    assert plan(~s({ name =~ "GET.*" })).params |> Map.values() |> Enum.member?("^(?:GET.*)$")

    {:ok, ast} = Parser.parse(~s'{ name =~ "(?=x)" }')
    assert {:error, %Ket.Error{code: :invalid_input}} = Compile.plan(ast)
  end
end
