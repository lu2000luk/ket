defmodule Ket.Analytics.DuckDB.CompatTest do
  # The syntax half of DuckDB's ClickHouse shim (11 §7.3, #194) on its own; the shared analytics suite runs the
  # rewritten statements on DuckDB.
  use ExUnit.Case, async: true

  alias Ket.Analytics.DuckDB.Compat

  test "parametric aggregates" do
    assert Compat.rewrite("SELECT quantile(0.5)(x) FROM t") ==
             "SELECT quantile_cont(x, 0.5) FROM t"

    assert Compat.rewrite("SELECT quantilesIf(0.5, 0.9)(x, c > 1)") ==
             "SELECT coalesce(quantile_cont(x, [0.5, 0.9]) FILTER (WHERE c > 1), list_resize([]::DOUBLE[], 2))"

    assert Compat.rewrite("groupUniqArray(3)(e)") ==
             "coalesce(list_slice(list(DISTINCT e) FILTER (WHERE e IS NOT NULL), 1, 3), [])"

    # a plain call is the macro's
    assert Compat.rewrite("groupArray(x)") == "groupArray(x)"
  end

  test "lambdas over several arrays run over the first array's indexes" do
    out = Compat.rewrite("arrayMap((a, b) -> a * b, xs, ys)")

    assert out =~
             ~r/\Alist_transform\(range\(1, len\(xs\) \+ 1\), lambda (__k\d+): \(xs\)\[\1\] \* \(ys\)\[\1\]\)\z/

    out = Compat.rewrite("arrayFilter((x, i) -> i = 1, a0, arrayEnumerate(a0))")
    assert out =~ "list_transform(list_filter(range(1, len(a0) + 1)"
    # one-array lambdas are the macros'
    assert Compat.rewrite("arrayMap(x -> x + 1, xs)") == "arrayMap(x -> x + 1, xs)"
  end

  test "multiIf of any length, CAST with a type string, tuple indexes, FINAL, state reads, backticks" do
    assert Compat.rewrite("multiIf(a, 1, b, 2, c, 3, d, 4, e, 5, f, 6, g, 7, h, 8, 9)") ==
             "(CASE WHEN a THEN 1 WHEN b THEN 2 WHEN c THEN 3 WHEN d THEN 4 WHEN e THEN 5 WHEN f THEN 6 " <>
               "WHEN g THEN 7 WHEN h THEN 8 ELSE 9 END)"

    assert Compat.rewrite("CAST(x, 'Array(String)')") == "CAST(x AS VARCHAR[])"
    assert Compat.rewrite("CAST(x AS UUID)") == "CAST(x AS UUID)"
    # a tuple type has no DuckDB name: the value keeps its positional shape
    assert Compat.rewrite("CAST(f(x, 'String'), 'Array(Tuple(String, String))')") ==
             "f(x, 'String')"

    assert Compat.rewrite("[map('a', 'x', 'b', toString(y)), map('a', 'z')]") ==
             "[map(['a', 'b'], ['x', toString(y)]), map(['a'], ['z'])]"

    assert Compat.rewrite("mapKeys(m), map()") == "mapKeys(m), map()"
    assert Compat.rewrite("SELECT t.1, f(x).2, a[i].3") == "SELECT t[1], f(x)[2], a[i][3]"

    assert Compat.rewrite("FROM db.cohort_members FINAL WHERE x") ==
             "FROM db.cohort_members WHERE x"

    assert Compat.rewrite("argMaxMerge(u.os)") == "arg_max(u.os, u.os__k)"
    assert Compat.rewrite("SELECT `a b` FROM `t`") == ~s(SELECT "a b" FROM "t")
  end

  test "JSON paths, ClickHouse escapes and natural logs" do
    assert Compat.rewrite("toString(properties.plan)") ==
             ~s{coalesce(json_extract_string(properties, '$."plan"'), '')}

    assert Compat.rewrite("SELECT `events`.`properties`.`a%2Eb`") ==
             ~s{SELECT json_extract_string("events"."properties", '$."a.b"')}

    assert Compat.rewrite("concat(a, '\\t', b)") == "concat(a, '\t', b)"
    assert Compat.rewrite("log(x) + log10(y)") == "ln(x) + log10(y)"
  end

  test "literals and comments never change" do
    sql = "SELECT 'quantile(0.5)(x) FINAL t.1' AS s -- multiIf(a, b, c) t.2\nFROM t"
    assert Compat.rewrite(sql) == sql
  end

  test "scalar WITHs are split off and inlined as literals" do
    assert {:ok, select, ["a", "b"], template} =
             Compat.split_scalars(
               "WITH 1 + 1 AS a, a * 2 AS b, x AS (SELECT a) SELECT a, b FROM x"
             )

    assert select == "SELECT 1 + 1 AS a, a * 2 AS b"

    assert template.(%{"a" => "2", "b" => "4"}) == "WITH x AS (SELECT 2)\nSELECT 2, 4 FROM x"
    assert Compat.split_scalars("SELECT 1") == :none
    assert Compat.literal("it's") == "'it''s'"
    assert Compat.literal([1, nil, true]) == "[1, NULL, true]"
  end

  test "murmurHash3_32 and sumMap macros return ClickHouse's values" do
    %{duck: duck} = Ket.DuckDBFixture.start()

    # ClickHouse: SELECT murmurHash3_32('hello'), murmurHash3_32(''), murmurHash3_32('a'), murmurHash3_32('$pageview')
    assert Ket.DuckDBFixture.q(
             duck,
             "SELECT murmurHash3_32('hello'), murmurHash3_32(''), murmurHash3_32('a'), murmurHash3_32('$pageview')"
           ) == [[613_153_351, 0, 1_009_084_850, 1_677_373_870]]

    # ClickHouse: ([2,3],[0.5,1]) (the zero sum of key 1 is left out)
    assert Ket.DuckDBFixture.q(duck, """
           SELECT sumMap([k], [CAST(v AS DOUBLE)]) FROM (SELECT * FROM (VALUES (1, 2.0), (1, -2.0), (3, 1.0), (2, 0.5)) AS t(k, v))
           """) == [[[[2, 3], [0.5, 1.0]]]]
  end

  test "one-argument JSONExtractString reads a JSON string and returns '' for anything else" do
    %{duck: duck} = Ket.DuckDBFixture.start()

    # ClickHouse: 'ads' (not JSON), '{"a":1}', '1', NULL-free: '', '', '', and the string itself for '"pro"'
    assert Ket.DuckDBFixture.q(duck, """
           SELECT list(JSONExtractString(v) ORDER BY i)
           FROM (VALUES (1, 'ads'), (2, '"pro"'), (3, '{"a":1}'), (4, '1'), (5, 'a@x.io')) AS t(i, v)
           """) == [[["", "pro", "", "", ""]]]
  end

  test "JSONExtract* over a table with a non-JSON row answer defaults instead of failing the scan" do
    %{duck: duck} = Ket.DuckDBFixture.start()

    # values computed per row (not constants the planner folds): users search and the DSR subject lookup scan
    # columns where one row may not be JSON
    rows = """
    (SELECT i, CASE i WHEN 1 THEN 'not json' WHEN 2 THEN '{"email":"a@x.io"}' WHEN 3 THEN '"pro"'
      WHEN 4 THEN '' END AS v FROM range(1, 6) AS r(i))
    """

    q = &Ket.DuckDBFixture.q(duck, String.replace(&1, "jx", rows))

    assert q.("SELECT list(JSONExtractString(v, 'email') ORDER BY i) FROM jx") ==
             [[["", "a@x.io", "", "", ""]]]

    assert q.("SELECT list(JSONExtractString(v) ORDER BY i) FROM jx") ==
             [[["", "", "pro", "", ""]]]

    assert q.("SELECT list(len(JSONExtractKeysAndValues(v, 'String')) ORDER BY i) FROM jx") ==
             [[[0, 1, 0, 0, 0]]]

    assert q.("SELECT count(*) FROM jx WHERE JSONExtractString(v, 'email') = 'a@x.io'") == [[1]]
  end
end
