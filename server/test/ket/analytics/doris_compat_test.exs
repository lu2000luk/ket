defmodule Ket.Analytics.DorisCompatTest do
  # The Doris rewrite of Ket's ClickHouse-flavoured statements (11 §3.4, §4.3; #197), construct by construct. The
  # compilers' whole statements are pinned by the Doris goldens (test/support/golden/doris).
  use ExUnit.Case, async: true

  alias Ket.Analytics.Doris
  alias Ket.Analytics.Doris.Compat
  alias Ket.Analytics.Error, as: AError
  alias Ket.Query.Executor

  defp rw(sql), do: Compat.rewrite(sql)

  test "functions, with string literals, quoted names and placeholders left as they are" do
    assert rw("SELECT toString(x) AS s, count() AS n, 'toString(a, b)' AS t FROM ket.events") ==
             "SELECT cast(x AS STRING) AS s, count(*) AS n, 'toString(a, b)' AS t FROM ket.events"

    assert rw("SELECT countIf(a = {p0:String}) FROM t") ==
             "SELECT coalesce(sum(CASE WHEN a = {p0:String} THEN 1 ELSE 0 END), 0) FROM t"

    assert rw("SELECT argMaxIf(v, ts, c) FROM t") ==
             "SELECT max_by(if(c, v, NULL), if(c, ts, NULL)) FROM t"

    assert rw("SELECT bitTest(m, 2), has(a, 1), splitByChar('/', p) FROM t") ==
             "SELECT (bitand(m, 4) != 0), array_contains(a, 1), split_by_string(p, '/') FROM t"
  end

  test "nested calls rewrite inside out" do
    assert rw("SELECT toUInt64(countIf(level >= 1)) FROM t") ==
             "SELECT cast(coalesce(sum(CASE WHEN level >= 1 THEN 1 ELSE 0 END), 0) AS BIGINT) FROM t"
  end

  test "parametric aggregates" do
    assert rw("SELECT quantilesIf(0.5, 0.9)(d, c > 1) AS q FROM t") ==
             "SELECT percentile_array(if(c > 1, d, NULL), [0.5, 0.9]) AS q FROM t"

    assert rw("SELECT quantileIfMerge(0.5)(q2) FROM t") ==
             "SELECT percentile_approx_merge(q2) FROM t"

    assert rw("SELECT windowFunnel(60)(ts, a, b) FROM t") ==
             "SELECT window_funnel(60, 'default', ts, a, b) FROM t"
  end

  test "tuples become structs, .N becomes struct_element, lambdas stay" do
    assert rw("SELECT groupArray((ts, m)) AS evs, x.1 AS a FROM t") ==
             "SELECT collect_list(struct(ts, m)) AS evs, struct_element(x, 1) AS a FROM t"

    assert rw(
             "SELECT arrayFilter((x, i) -> i = 1 OR x.2 != a0[i - 1].2, a0, arrayEnumerate(a0)) FROM t"
           ) ==
             "SELECT array_filter((x, i) -> i = 1 OR struct_element(x, 2) != struct_element(a0[i - 1], 2), " <>
               "a0, array_enumerate(a0)) FROM t"

    assert rw("SELECT x FROM t WHERE x IN (1, 2)") == "SELECT x FROM t WHERE x IN (1, 2)"
  end

  test "time: instants stay UTC, the tz applies around the calendar step" do
    assert rw("SELECT toStartOfDay(ts, {tz:String}) FROM t") ==
             "SELECT convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') FROM t"

    out = rw("SELECT formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket FROM t")
    assert out =~ "date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S')"
    assert out =~ "timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))"

    assert rw("SELECT now_ts + toIntervalMillisecond(1) FROM t") ==
             "SELECT now_ts + INTERVAL 1 MILLISECOND FROM t"
  end

  test "dateDiff counts unit boundaries crossed, as on ClickHouse" do
    assert rw("SELECT dateDiff('day', a, b) FROM t") ==
             "SELECT datediff(to_date(b), to_date(a)) FROM t"

    assert rw("SELECT dateDiff('hour', a, b) FROM t") ==
             "SELECT timestampdiff(HOUR, date_trunc(a, 'hour'), date_trunc(b, 'hour')) FROM t"

    assert rw("SELECT dateDiff('millisecond', a, b) FROM t") ==
             "SELECT timestampdiff(MILLISECOND, a, b) FROM t"
  end

  test "a zoned value steps its zone's calendar, a tz-less call reads its zone's clock" do
    # east of UTC, month step: local Mar 1 + 1 month is local Apr 1, not UTC Feb 28 23:00 + 1 month
    assert rw("SELECT toTimeZone(x, {tz:String}) + INTERVAL 1 MONTH FROM t") ==
             "SELECT convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 MONTH), {tz:String}, 'UTC') FROM t"

    assert rw("SELECT subtractDays(toTimeZone(now_ts, {tz:String}), 7) FROM t") ==
             "SELECT convert_tz(days_sub(convert_tz(now_ts, 'UTC', {tz:String}), 7), {tz:String}, 'UTC') FROM t"

    # a bucket start is zoned too: the next bucket is one local day later across DST
    assert rw("SELECT toStartOfDay(ts, {tz:String}) + INTERVAL 1 DAY FROM t") ==
             "SELECT convert_tz((convert_tz(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), " <>
               "{tz:String}, 'UTC'), 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC') FROM t"

    assert rw("SELECT toHour(toTimeZone(ts, 'Europe/Rome')) FROM t") ==
             "SELECT hour(convert_tz(ts, 'UTC', 'Europe/Rome')) FROM t"

    assert rw("SELECT toStartOfDay(toTimeZone(ts, 'Europe/Rome')) FROM t") ==
             "SELECT convert_tz(date_trunc(convert_tz(ts, 'UTC', 'Europe/Rome'), 'day'), 'Europe/Rome', 'UTC') FROM t"

    # sub-day steps and plain uses are the UTC instant; UTC is no zone
    assert rw(
             "SELECT toTimeZone(x, {tz:String}) + INTERVAL 1 HOUR, toTimeZone(y, {tz:String}) FROM t"
           ) ==
             "SELECT x + INTERVAL 1 HOUR, y FROM t"

    assert rw("SELECT toTimeZone(toTimeZone(x, {tz:String}) - INTERVAL 1 WEEK, 'UTC') FROM t") ==
             "SELECT convert_tz((convert_tz(x, 'UTC', {tz:String}) - INTERVAL 1 WEEK), {tz:String}, 'UTC') FROM t"
  end

  test "scalar WITH is inlined; CTEs stay" do
    assert rw("WITH 1 + 1 AS two, two * 3 AS six SELECT six AS s FROM t WHERE x = two") ==
             "SELECT ((1 + 1) * 3) AS s FROM t WHERE x = (1 + 1)"

    assert rw("WITH c AS (SELECT 1 AS x), 2 AS two SELECT x + two FROM c") ==
             "WITH c AS (SELECT 1 AS x)\nSELECT x + (2) FROM c"
  end

  test "LIMIT n BY becomes a row_number window over the scope" do
    out = rw("SELECT k, v FROM t ORDER BY k, v DESC LIMIT 2 BY k")

    assert out ==
             "SELECT k, v FROM (SELECT *, row_number() OVER (PARTITION BY k ORDER BY k, v DESC) AS _ket_rn " <>
               "FROM (SELECT k, v FROM t) AS _ket_lb1) AS _ket_lb2 WHERE _ket_rn <= 2 ORDER BY k, v DESC"
  end

  test "FINAL: soft-deleted tables filter is_deleted, others read the table" do
    assert rw("SELECT * FROM ket.user_properties FINAL WHERE x = 1") ==
             "SELECT * FROM (SELECT * FROM ket.user_properties WHERE is_deleted = 0) AS user_properties WHERE x = 1"

    assert rw("SELECT * FROM ket.events AS e FINAL WHERE x = 1") ==
             "SELECT * FROM ket.events AS e WHERE x = 1"
  end

  test "arrayJoin in a select list and inline ARRAY JOIN become LATERAL VIEWs" do
    out = rw("SELECT arrayJoin(arr) AS e, e + 1 AS f FROM t WHERE x")

    assert out =~
             ~r/^SELECT e, e \+ 1 AS f FROM t\s+LATERAL VIEW explode\(arr\) _ket_lv\d+ AS e\s+WHERE x$/

    out = rw("SELECT a FROM t ARRAY JOIN xs AS a WHERE a > 1")
    assert out =~ ~r/^SELECT a FROM t LATERAL VIEW explode\(xs\) _ket_lv\d+ AS a\s+WHERE a > 1$/
  end

  test "derived tables get an alias; joins lose ClickHouse strictness" do
    assert rw("SELECT a FROM (SELECT a FROM t) WHERE a > 1") ==
             "SELECT a FROM (SELECT a FROM t) AS _ket_d1 WHERE a > 1"

    assert rw("SELECT a FROM t ANY LEFT JOIN (SELECT a FROM u) AS x ON t.a = x.a") ==
             "SELECT a FROM t LEFT JOIN (SELECT a FROM u) AS x ON t.a = x.a"

    assert rw("SELECT a FROM t WHERE a GLOBAL IN (SELECT a FROM u)") ==
             "SELECT a FROM t WHERE a IN (SELECT a FROM u)"
  end

  test "JSON sub-columns are VARIANT subscripts, %2E is the key's dot" do
    assert rw("SELECT toString(properties.`$browser`) FROM t") ==
             "SELECT cast(properties['$browser'] AS STRING) FROM t"

    assert rw("SELECT e.properties.`a%2Eb`.c FROM t AS e") ==
             "SELECT e.properties['a.b']['c'] FROM t AS e"
  end

  test "lagInFrame drops its frame clause" do
    assert rw(
             "SELECT lagInFrame(m, 1, 0) OVER (PARTITION BY u ORDER BY ts, m ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS pm FROM t"
           ) ==
             "SELECT lag(m, 1, 0) OVER (PARTITION BY u ORDER BY ts, m) AS pm FROM t"
  end

  test "WITH FILL the compilers did not route through fill/6 joins a bucket grid" do
    out =
      rw(
        "SELECT b, v FROM (SELECT b, sum(x) AS v FROM t GROUP BY b ORDER BY b WITH FILL FROM f0 TO f1 STEP INTERVAL 1 DAY)"
      )

    assert out =~ "days_add(convert_tz(f0, 'UTC', {tz:String}), _ket_i)"
    assert out =~ "ifnull(f.v, 0) AS v"
    refute out =~ "WITH FILL"
  end

  test "SETTINGS and FORMAT tails are dropped" do
    assert rw("SELECT 1 FROM t SETTINGS max_threads = 1") == "SELECT 1 FROM t"
  end

  test "unsupported names the ClickHouse functions left over" do
    out = rw("SELECT arrayFold((acc, x) -> acc, evs, 0) AS f FROM t")
    assert Compat.unsupported(out) == ["arrayFold"]
    assert Compat.unsupported(rw("SELECT toString(x) FROM t")) == []
    assert Compat.unsupported(rw("SELECT ket_canon(user_id) FROM t")) == ["ket_canon"]
    # a camel-case word inside a literal is not a call
    assert Compat.unsupported("SELECT 'arrayFold(x)' FROM t") == []
  end

  test "text the rewrite cannot parse is invalid_input, not a crash" do
    assert {:error, %AError{code: "invalid_input"}} = Doris.query({"SELECT (1", %{}}, [])
    assert Executor.map_error(%AError{code: "invalid_input", message: "m"}).code == :invalid_input
  end

  test "top_aliases aliases only the wrapper, never the raw query inside" do
    raw = "SELECT * FROM (\nSELECT toString(x) FROM (SELECT 1 AS x)\n) LIMIT 5"

    assert Compat.top_aliases(raw) ==
             "SELECT * FROM (\nSELECT toString(x) FROM (SELECT 1 AS x)\n) AS _ket_d1 LIMIT 5"
  end

  test "the fill grid covers keys times buckets, NULL defaults stay NULL" do
    out =
      Compat.fill(
        "  SELECT s, b, v FROM x",
        ["s"],
        "b",
        "HOUR",
        [{"v", "NULL"}],
        {"f0", "f1", "  "}
      )

    assert out =~ "SELECT k.s AS s, g.b AS b, f.v AS v"
    assert out =~ "hours_add(f0, _ket_i)"
    assert out =~ "ON f.s <=> k.s AND f.b = g.b"
    assert out =~ "WHERE b < f1"
  end
end
