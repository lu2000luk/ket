defmodule Ket.Obs.ESGoldenTest do
  # #404 (21 §5.3.5, 11 §8): the SQL every query DSL construct and aggregation of the Elasticsearch subset compiles
  # to, per analytics dialect, pinned in test/support/golden/<dialect>/obs, and the refused constructs (Doris: the
  # goldens and the Compat check, R-25).
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.ES
  alias Ket.Obs.ES.{Indices, Lucene}
  alias Ket.Test.EsCases, as: Cases
  alias Ket.Test.Golden

  @now 1_793_491_200_000

  defp check(name, index, body) do
    fun = fn -> ES.statements(index, body, now_ms: @now) end
    stmts = Golden.check!("obs", name, fun)
    assert is_list(stmts) and stmts != [], "#{inspect(name)}: #{inspect(stmts)}"

    for stmt <- Analytics.with_backend(:doris, fun) do
      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), stmt.sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end
  end

  test "searches: every query clause, sort, search_after and _source" do
    for {index, body} <- Cases.searches(), do: check({:es, index, body}, index, body)
  end

  test "aggregations: every bucket and metric aggregation, two levels deep" do
    for {index, body} <- Cases.aggs(), do: check({:es, index, body}, index, body)
  end

  test "the refused constructs answer their Elasticsearch error type" do
    for {index, body, type} <- Cases.unsupported() do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{type: ^type}}} =
               ES.statements(index, body, now_ms: @now),
             inspect(body)
    end
  end

  test "a masked field is a security_exception; unmapped fields match nothing" do
    body = %{"query" => %{"term" => %{"attributes.user.id" => "u1"}}}

    assert {:error, %Ket.Error{code: :forbidden, details: %{type: "security_exception"}}} =
             ES.statements("ket-logs", body,
               now_ms: @now,
               mask_pii: true,
               masked_keys: MapSet.new()
             )

    assert [_ | _] = ES.statements("ket-logs", body, now_ms: @now)
    assert :unmapped = Indices.field("ket-logs", "no.such.field")

    assert [_ | _] =
             ES.statements("ket-logs", %{"query" => %{"term" => %{"no.such.field" => "x"}}},
               now_ms: @now
             )
  end

  test "index expressions resolve patterns, lists and exclusions" do
    assert {:ok, ["ket-logs"]} = Indices.resolve("ket-logs")
    assert {:ok, all} = Indices.resolve("ket-*")
    assert length(all) == 5

    assert {:ok, ["ket-events", "ket-requests"]} =
             Indices.resolve("ket-events,ket-requests") |> sorted()

    assert {:ok, rest} = Indices.resolve("ket-*,-ket-metrics")
    refute "ket-metrics" in rest
    assert :error = Indices.resolve("logs-*")
  end

  defp sorted({:ok, l}), do: {:ok, Enum.sort(l)}

  test "query_string: the Lucene subset" do
    assert {:ok, {:or, {:term, nil, "a", false}, {:phrase, nil, "b c"}}} =
             Lucene.parse(~s(a OR "b c"))

    assert {:ok, {:and, {:term, "f", "x*", true}, {:not, {:exists, "g"}}}} =
             Lucene.parse("f:x* AND NOT g:*")

    assert {:ok, {:range, "n", {"1", true}, {"5", false}}} = Lucene.parse("n:[1 TO 5}")
    assert {:error, _} = Lucene.parse("f:(a")
  end
end
