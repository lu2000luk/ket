-- ClickHouse function shim for DuckDB (11 §3.4, as built #194). The query compilers write ClickHouse function
-- names wherever DuckDB has a one-expression equivalent; these schema macros give them that meaning, so the
-- ClickHouse text stays byte-identical and only syntax (parametric aggregates, WITH FILL, LIMIT BY, ARRAY JOIN,
-- scalar WITH, JSON paths) goes through Ket.Analytics.Dialect.DuckDB. Applied after the migrations on every
-- migrate (CREATE OR REPLACE: idempotent, not a migration version). Instants are UTC TIMESTAMPs; a `tz` argument
-- is the local wall clock of that zone.

CREATE OR REPLACE TYPE {database}.Float64 AS DOUBLE;
CREATE OR REPLACE TYPE {database}.Float32 AS FLOAT;

-- ---- internal helpers ----

-- the local wall clock of instant `x` in `tz`, and back (DST gaps and folds resolve like ClickHouse: the later)
CREATE OR REPLACE MACRO {database}._ket_local(x, tz) AS timezone(tz, CAST(x AS TIMESTAMP) AT TIME ZONE 'UTC');
CREATE OR REPLACE MACRO {database}._ket_utc(x, tz) AS CAST(timezone(tz, CAST(x AS TIMESTAMP)) AS TIMESTAMP);

-- any of TIMESTAMP, TIMESTAMPTZ, DATE, text or epoch seconds as a UTC instant. Macros cannot overload on type,
-- so the type is a CASE on typeof; every branch must bind for every type (hence the VARCHAR round trips), and the
-- argument is bound once through a one-element lambda: a macro repeating its argument grows exponentially when
-- calls nest (toTimeZone(addDays(toDateTime64(toDate(…)))) is common).
CREATE OR REPLACE MACRO {database}._ket_ts(x) AS
  list_transform([x], lambda v: CASE
    WHEN typeof(v) IN ('TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'HUGEINT', 'UTINYINT', 'USMALLINT', 'UINTEGER',
                       'UBIGINT', 'FLOAT', 'DOUBLE')
      THEN CAST(to_timestamp(CAST(CAST(v AS VARCHAR) AS DOUBLE)) AS TIMESTAMP)
    WHEN typeof(v) = 'TIMESTAMP WITH TIME ZONE' THEN CAST(CAST(CAST(v AS VARCHAR) AS TIMESTAMPTZ) AS TIMESTAMP)
    ELSE CAST(CAST(v AS VARCHAR) AS TIMESTAMP)
  END)[1];

-- as `_ket_ts`, but text and dates are local time in `tz` (ClickHouse parses a string in the target zone)
CREATE OR REPLACE MACRO {database}._ket_ts_in(x, tz) AS
  list_transform([x], lambda v: CASE WHEN typeof(v) IN ('VARCHAR', 'DATE')
    THEN _ket_utc(CAST(CAST(v AS VARCHAR) AS TIMESTAMP), tz) ELSE _ket_ts(v) END)[1];

-- ---- types and conversions ----

CREATE OR REPLACE MACRO {database}.toString(x) AS CAST(x AS VARCHAR);
CREATE OR REPLACE MACRO {database}.toFloat64(x) AS CAST(x AS DOUBLE);
CREATE OR REPLACE MACRO {database}.toFloat32(x) AS CAST(x AS FLOAT);
CREATE OR REPLACE MACRO {database}.toUInt8(x) AS CAST(x AS UTINYINT);
CREATE OR REPLACE MACRO {database}.toUInt16(x) AS CAST(x AS USMALLINT);
CREATE OR REPLACE MACRO {database}.toUInt32(x) AS CAST(x AS UINTEGER);
CREATE OR REPLACE MACRO {database}.toUInt64(x) AS CAST(x AS UBIGINT);
CREATE OR REPLACE MACRO {database}.toInt8(x) AS CAST(x AS TINYINT);
CREATE OR REPLACE MACRO {database}.toInt16(x) AS CAST(x AS SMALLINT);
CREATE OR REPLACE MACRO {database}.toInt32(x) AS CAST(x AS INTEGER);
CREATE OR REPLACE MACRO {database}.toInt64(x) AS CAST(x AS BIGINT);
CREATE OR REPLACE MACRO {database}.toFloat64OrNull(x) AS TRY_CAST(x AS DOUBLE);
CREATE OR REPLACE MACRO {database}.toFloat64OrZero(x) AS coalesce(TRY_CAST(x AS DOUBLE), 0);
CREATE OR REPLACE MACRO {database}.toUUID(x) AS CAST(x AS UUID);
CREATE OR REPLACE MACRO {database}.toNullable(x) AS x;
CREATE OR REPLACE MACRO {database}.toJSONString(x) AS CAST(to_json(x) AS VARCHAR);
CREATE OR REPLACE MACRO {database}.isNotNull(x) AS x IS NOT NULL;
CREATE OR REPLACE MACRO {database}.ifNotFinite(x, y) AS CASE WHEN isfinite(x) THEN x ELSE y END;
CREATE OR REPLACE MACRO {database}.multiIf(a, b, c) AS CASE WHEN a THEN b ELSE c END,
  (a, b, c, d, e) AS CASE WHEN a THEN b WHEN c THEN d ELSE e END,
  (a, b, c, d, e, f, g) AS CASE WHEN a THEN b WHEN c THEN d WHEN e THEN f ELSE g END,
  (a, b, c, d, e, f, g, h, i) AS CASE WHEN a THEN b WHEN c THEN d WHEN e THEN f WHEN g THEN h ELSE i END,
  (a, b, c, d, e, f, g, h, i, j, k) AS
    CASE WHEN a THEN b WHEN c THEN d WHEN e THEN f WHEN g THEN h WHEN i THEN j ELSE k END,
  (a, b, c, d, e, f, g, h, i, j, k, l, m) AS
    CASE WHEN a THEN b WHEN c THEN d WHEN e THEN f WHEN g THEN h WHEN i THEN j WHEN k THEN l ELSE m END,
  (a, b, c, d, e, f, g, h, i, j, k, l, m, n, o) AS
    CASE WHEN a THEN b WHEN c THEN d WHEN e THEN f WHEN g THEN h WHEN i THEN j WHEN k THEN l WHEN m THEN n ELSE o END;

-- ---- time ----

CREATE OR REPLACE MACRO {database}.fromUnixTimestamp64Milli(x) AS epoch_ms(CAST(x AS BIGINT)),
  (x, tz) AS epoch_ms(CAST(x AS BIGINT));
CREATE OR REPLACE MACRO {database}.toUnixTimestamp64Milli(x) AS epoch_ms(CAST(x AS TIMESTAMP));
CREATE OR REPLACE MACRO {database}.toUnixTimestamp64Micro(x) AS epoch_us(CAST(x AS TIMESTAMP));
CREATE OR REPLACE MACRO {database}.toUnixTimestamp(x) AS CAST(floor(epoch(_ket_ts(x))) AS BIGINT),
  (x, tz) AS CAST(floor(epoch(_ket_ts_in(x, tz))) AS BIGINT);
-- ClickHouse DateTime has whole seconds; DateTime64(3) milliseconds
CREATE OR REPLACE MACRO {database}.toDateTime(x) AS date_trunc('second', _ket_ts(x)),
  (x, tz) AS date_trunc('second', _ket_ts_in(x, tz));
CREATE OR REPLACE MACRO {database}.toDateTime64(x, p) AS date_trunc('millisecond', _ket_ts(x)),
  (x, p, tz) AS date_trunc('millisecond', _ket_ts_in(x, tz));
-- the instant stays; only ClickHouse's display zone changes
CREATE OR REPLACE MACRO {database}.toTimeZone(x, tz) AS _ket_ts(x);
CREATE OR REPLACE MACRO {database}.toDate(x) AS
  list_transform([x], lambda v: CASE WHEN typeof(v) IN ('VARCHAR', 'DATE') THEN CAST(CAST(v AS VARCHAR) AS DATE)
    ELSE CAST(_ket_ts(v) AS DATE) END)[1],
  (x, tz) AS CAST(_ket_local(_ket_ts(x), tz) AS DATE);
CREATE OR REPLACE MACRO {database}.toStartOfMinute(x) AS date_trunc('minute', _ket_ts(x));
CREATE OR REPLACE MACRO {database}.toStartOfFiveMinutes(x) AS time_bucket(INTERVAL 5 MINUTE, _ket_ts(x));
CREATE OR REPLACE MACRO {database}.toStartOfHour(x) AS date_trunc('hour', _ket_ts(x)),
  (x, tz) AS _ket_utc(date_trunc('hour', _ket_local(x, tz)), tz);
CREATE OR REPLACE MACRO {database}.toStartOfDay(x) AS date_trunc('day', _ket_ts(x)),
  (x, tz) AS _ket_utc(date_trunc('day', _ket_local(x, tz)), tz);
-- mode 1: ISO weeks (Monday), the only mode Ket uses; returns a Date like ClickHouse
CREATE OR REPLACE MACRO {database}.toStartOfWeek(x, mode) AS CAST(date_trunc('week', _ket_ts(x)) AS DATE),
  (x, mode, tz) AS CAST(date_trunc('week', _ket_local(x, tz)) AS DATE);
CREATE OR REPLACE MACRO {database}.toStartOfMonth(x) AS CAST(date_trunc('month', _ket_ts(x)) AS DATE),
  (x, tz) AS CAST(date_trunc('month', _ket_local(x, tz)) AS DATE);
CREATE OR REPLACE MACRO {database}.toStartOfYear(x) AS CAST(date_trunc('year', _ket_ts(x)) AS DATE),
  (x, tz) AS CAST(date_trunc('year', _ket_local(x, tz)) AS DATE);
CREATE OR REPLACE MACRO {database}.toStartOfInterval(x, i) AS time_bucket(i, _ket_ts(x)),
  (x, i, tz) AS _ket_utc(time_bucket(i, _ket_local(x, tz)), tz);
CREATE OR REPLACE MACRO {database}.toRelativeDayNum(x) AS
  CAST(date_diff('day', DATE '1970-01-01', CAST(_ket_ts(x) AS DATE)) AS BIGINT),
  (x, tz) AS CAST(date_diff('day', DATE '1970-01-01', CAST(_ket_local(x, tz) AS DATE)) AS BIGINT);
CREATE OR REPLACE MACRO {database}.toRelativeMonthNum(x) AS year(_ket_ts(x)) * 12 + month(_ket_ts(x)),
  (x, tz) AS year(_ket_local(x, tz)) * 12 + month(_ket_local(x, tz));
CREATE OR REPLACE MACRO {database}.toYear(x) AS year(_ket_ts(x)), (x, tz) AS year(_ket_local(x, tz));
-- date parts of the query builder's formulas (15 §7.2) and the time heatmap; toDayOfWeek is ClickHouse's mode 0:
-- ISO weekdays, Monday 1 … Sunday 7
CREATE OR REPLACE MACRO {database}.toMonth(x) AS month(_ket_ts(x)), (x, tz) AS month(_ket_local(x, tz));
CREATE OR REPLACE MACRO {database}.toDayOfMonth(x) AS day(_ket_ts(x)), (x, tz) AS day(_ket_local(x, tz));
CREATE OR REPLACE MACRO {database}.toHour(x) AS hour(_ket_ts(x)), (x, tz) AS hour(_ket_local(x, tz));
CREATE OR REPLACE MACRO {database}.toDayOfWeek(x) AS isodow(_ket_ts(x)),
  (x, mode) AS isodow(_ket_ts(x)),
  (x, mode, tz) AS isodow(_ket_local(x, tz));
CREATE OR REPLACE MACRO {database}.toYYYYMM(x) AS year(_ket_ts(x)) * 100 + month(_ket_ts(x));
CREATE OR REPLACE MACRO {database}.toIntervalMillisecond(n) AS to_milliseconds(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.toIntervalSecond(n) AS to_seconds(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.toIntervalMinute(n) AS to_minutes(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.toIntervalHour(n) AS to_hours(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.toIntervalDay(n) AS to_days(CAST(n AS INTEGER));
-- calendar arithmetic: days and up move on the local wall clock of the query's zone, seconds to hours are
-- absolute (ClickHouse applies the DateTime's own zone; Ket's compilers call these on values in the tz param's
-- zone, which the backend puts in the `ket_tz` variable). A DATE argument becomes its UTC midnight; date-typed
-- arithmetic is Dialect.DuckDB.add_days/2.
CREATE OR REPLACE MACRO {database}._ket_tz() AS coalesce(getvariable('ket_tz'), 'UTC');
CREATE OR REPLACE MACRO {database}._ket_iv(n, u) AS
  CASE upper(u)
    WHEN 'DAY' THEN to_days(CAST(n AS INTEGER)) WHEN 'WEEK' THEN to_weeks(CAST(n AS INTEGER))
    WHEN 'MONTH' THEN to_months(CAST(n AS INTEGER)) WHEN 'YEAR' THEN to_years(CAST(n AS INTEGER))
  END;
CREATE OR REPLACE MACRO {database}._ket_shift(x, tz, n, u) AS _ket_utc(_ket_local(x, tz) + _ket_iv(n, u), tz);
CREATE OR REPLACE MACRO {database}.addSeconds(x, n) AS _ket_ts(x) + to_seconds(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.addMinutes(x, n) AS _ket_ts(x) + to_minutes(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.addHours(x, n) AS _ket_ts(x) + to_hours(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.addDays(x, n) AS _ket_shift(x, _ket_tz(), n, 'DAY');
CREATE OR REPLACE MACRO {database}.addWeeks(x, n) AS _ket_shift(x, _ket_tz(), n, 'WEEK');
CREATE OR REPLACE MACRO {database}.addMonths(x, n) AS _ket_shift(x, _ket_tz(), n, 'MONTH');
CREATE OR REPLACE MACRO {database}.addYears(x, n) AS _ket_shift(x, _ket_tz(), n, 'YEAR');
CREATE OR REPLACE MACRO {database}.subtractSeconds(x, n) AS _ket_ts(x) - to_seconds(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.subtractMinutes(x, n) AS _ket_ts(x) - to_minutes(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.subtractHours(x, n) AS _ket_ts(x) - to_hours(CAST(n AS BIGINT));
CREATE OR REPLACE MACRO {database}.subtractDays(x, n) AS _ket_shift(x, _ket_tz(), -(n), 'DAY');
CREATE OR REPLACE MACRO {database}.subtractWeeks(x, n) AS _ket_shift(x, _ket_tz(), -(n), 'WEEK');
CREATE OR REPLACE MACRO {database}.subtractMonths(x, n) AS _ket_shift(x, _ket_tz(), -(n), 'MONTH');
CREATE OR REPLACE MACRO {database}.subtractYears(x, n) AS _ket_shift(x, _ket_tz(), -(n), 'YEAR');
CREATE OR REPLACE MACRO {database}.match(s, re) AS regexp_matches(s, re);
CREATE OR REPLACE MACRO {database}.regexpExtract(s, re, i) AS regexp_extract(s, re, i);
CREATE OR REPLACE MACRO {database}.hasAny(a, b) AS list_has_any(a, b);
CREATE OR REPLACE MACRO {database}.lengthUTF8(s) AS length(s);
CREATE OR REPLACE MACRO {database}.UUIDv7ToDateTime(u) AS
  epoch_ms(CAST(('0x' || left(replace(CAST(u AS VARCHAR), '-', ''), 12)) AS BIGINT));
-- ClickHouse formats `%i` as minutes and `%z` as +hhmm; the offset is the zone's at that instant (a lambda binds
-- the instant once)
CREATE OR REPLACE MACRO {database}.formatDateTime(x, f, tz) AS
  list_transform([_ket_ts(x)], lambda t:
    strftime(_ket_local(t, tz), replace(replace(f, '%i', '%M'), '%z', ''))
    || CASE WHEN f LIKE '%\%z%' ESCAPE '\' THEN
         (CASE WHEN epoch(_ket_local(t, tz)) < epoch(t) THEN '-' ELSE '+' END)
         || lpad(CAST(CAST(floor(abs(epoch(_ket_local(t, tz)) - epoch(t)) / 3600) AS BIGINT) AS VARCHAR), 2, '0')
         || lpad(CAST(CAST(floor((abs(epoch(_ket_local(t, tz)) - epoch(t)) % 3600) / 60) AS BIGINT) AS VARCHAR), 2, '0')
       ELSE '' END)[1];

-- ---- aggregates ----

CREATE OR REPLACE MACRO {database}.countIf(c) AS count(*) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.sumIf(x, c) AS coalesce(sum(x) FILTER (WHERE c), 0);
CREATE OR REPLACE MACRO {database}.avgIf(x, c) AS avg(x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.minIf(x, c) AS min(x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.maxIf(x, c) AS max(x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.anyIf(x, c) AS any_value(x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.anyIfOrNull(x, c) AS any_value(x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.avgOrNull(x) AS avg(x);
CREATE OR REPLACE MACRO {database}.uniq(x) AS count(DISTINCT x);
CREATE OR REPLACE MACRO {database}.uniqExact(x) AS count(DISTINCT x);
CREATE OR REPLACE MACRO {database}.uniqIf(x, c) AS count(DISTINCT x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.uniqExactIf(x, c) AS count(DISTINCT x) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.argMaxIf(v, k, c) AS arg_max(v, k) FILTER (WHERE c);
CREATE OR REPLACE MACRO {database}.argMinIf(v, k, c) AS arg_min(v, k) FILTER (WHERE c);
-- ClickHouse skips NULLs and gives [] for no rows
CREATE OR REPLACE MACRO {database}.groupArray(x) AS coalesce(list(x) FILTER (WHERE x IS NOT NULL), []);
CREATE OR REPLACE MACRO {database}.groupUniqArray(x) AS coalesce(list(DISTINCT x) FILTER (WHERE x IS NOT NULL), []);
CREATE OR REPLACE MACRO {database}.groupUniqArrayIf(x, c) AS
  coalesce(list(DISTINCT x) FILTER (WHERE c AND x IS NOT NULL), []);
-- element-wise sums of arrays (shorter ones count as zeros)
CREATE OR REPLACE MACRO {database}.sumForEach(a) AS
  coalesce(list_reduce(list(a), lambda acc, y: list_transform(list_zip(acc, y), lambda p: coalesce(p[1], 0) + coalesce(p[2], 0)), []), []);
CREATE OR REPLACE MACRO {database}.avgForEach(a) AS
  list_transform(list_zip(sumForEach(a), list_resize([]::DOUBLE[], len(sumForEach(a)), CAST(count(a) AS DOUBLE))), lambda p: p[1] / p[2]);

-- ---- arrays, maps, tuples ----

CREATE OR REPLACE MACRO {database}.arrayMap(f, a) AS list_transform(a, f);
CREATE OR REPLACE MACRO {database}.arrayFilter(f, a) AS list_filter(a, f);
CREATE OR REPLACE MACRO {database}.arrayCount(f, a) AS len(list_filter(a, f));
CREATE OR REPLACE MACRO {database}.arrayExists(f, a) AS len(list_filter(a, f)) > 0;
CREATE OR REPLACE MACRO {database}.arrayFirst(f, a) AS list_filter(a, f)[1];
CREATE OR REPLACE MACRO {database}.arraySort(a) AS list_sort(a);
CREATE OR REPLACE MACRO {database}.arraySum(a) AS coalesce(list_sum(a), 0),
  (f, a) AS coalesce(list_sum(list_transform(a, f)), 0);
CREATE OR REPLACE MACRO {database}.arrayMax(a) AS list_max(a), (f, a) AS list_max(list_transform(a, f));
CREATE OR REPLACE MACRO {database}.arrayMin(a) AS list_min(a), (f, a) AS list_min(list_transform(a, f));
CREATE OR REPLACE MACRO {database}.arrayConcat(a, b) AS list_concat(a, b), (a, b, c) AS list_concat(a, b, c);
CREATE OR REPLACE MACRO {database}.arrayPushBack(a, x) AS list_append(a, x);
CREATE OR REPLACE MACRO {database}.arrayPushFront(a, x) AS list_prepend(x, a);
CREATE OR REPLACE MACRO {database}.arrayResize(a, n) AS list_resize(a, n);
CREATE OR REPLACE MACRO {database}.arrayEnumerate(a) AS range(1, len(a) + 1);
CREATE OR REPLACE MACRO {database}.arrayStringConcat(a) AS array_to_string(a, ''),
  (a, sep) AS array_to_string(a, sep);
-- 1-based like ClickHouse; offset < 0 counts from the end
CREATE OR REPLACE MACRO {database}.arraySlice(a, o) AS
  list_slice(a, CASE WHEN o < 0 THEN len(a) + o + 1 ELSE o END, len(a)),
  (a, o, n) AS list_slice(a, CASE WHEN o < 0 THEN len(a) + o + 1 ELSE o END,
                          CASE WHEN o < 0 THEN len(a) + o + n ELSE o + n - 1 END);
CREATE OR REPLACE MACRO {database}.arrayElement(a, i) AS list_extract(a, CAST(i AS BIGINT));
CREATE OR REPLACE MACRO {database}.indexOf(a, x) AS coalesce(list_position(a, x), 0);
CREATE OR REPLACE MACRO {database}.has(a, x) AS list_contains(a, x);
CREATE OR REPLACE MACRO {database}.tupleElement(t, i) AS struct_extract(t, i);
CREATE OR REPLACE MACRO {database}.mapKeys(m) AS map_keys(m);
CREATE OR REPLACE MACRO {database}.mapValues(m) AS map_values(m);
CREATE OR REPLACE MACRO {database}.splitByChar(sep, s) AS string_split(s, sep);

-- ---- strings, hashes, bits ----

CREATE OR REPLACE MACRO {database}.startsWith(s, p) AS starts_with(CAST(s AS VARCHAR), p);
CREATE OR REPLACE MACRO {database}.endsWith(s, p) AS ends_with(CAST(s AS VARCHAR), p);
CREATE OR REPLACE MACRO {database}.notEmpty(x) AS len(x) > 0;
CREATE OR REPLACE MACRO {database}.lowerUTF8(s) AS lower(s);
CREATE OR REPLACE MACRO {database}.trimBoth(s) AS trim(s);
CREATE OR REPLACE MACRO {database}.trimLeft(s) AS ltrim(s);
CREATE OR REPLACE MACRO {database}.trimRight(s) AS rtrim(s);
CREATE OR REPLACE MACRO {database}.leftUTF8(s, n) AS left(s, n);
CREATE OR REPLACE MACRO {database}.positionCaseInsensitiveUTF8(h, n) AS instr(lower(h), lower(n));
CREATE OR REPLACE MACRO {database}.replaceRegexpAll(s, re, r) AS regexp_replace(s, re, r, 'g');
CREATE OR REPLACE MACRO {database}.replaceRegexpOne(s, re, r) AS regexp_replace(s, re, r);
CREATE OR REPLACE MACRO {database}.domainWithoutWWW(u) AS
  regexp_extract(u, '^(?:[A-Za-z][A-Za-z0-9+.-]*:)?//(?:[^@/]*@)?(?:www\.)?([^/:?#]+)', 1);
CREATE OR REPLACE MACRO {database}.cityHash64(x) AS hash(x), (x, y) AS hash(x, y);
CREATE OR REPLACE MACRO {database}.cosineDistance(a, b) AS
  1 - list_cosine_similarity(CAST(a AS FLOAT[]), CAST(b AS FLOAT[]));
CREATE OR REPLACE MACRO {database}.L2Norm(a) AS sqrt(list_sum(list_transform(a, lambda _n2: _n2 * _n2)));
CREATE OR REPLACE MACRO {database}.L2SquaredDistance(a, b) AS
  list_sum(list_transform(list_zip(a, b), lambda _d2: (_d2[1] - _d2[2]) * (_d2[1] - _d2[2])));
CREATE OR REPLACE MACRO {database}.sipHash64(x) AS hash(x);
CREATE OR REPLACE MACRO {database}.bitTest(n, i) AS CAST((CAST(n AS UBIGINT) >> CAST(i AS UBIGINT)) & 1 AS UTINYINT);
CREATE OR REPLACE MACRO {database}.bitAnd(a, b) AS a & b;
CREATE OR REPLACE MACRO {database}.currentDatabase() AS current_schema();

-- ---- table functions ----

CREATE OR REPLACE MACRO {database}.numbers(n) AS TABLE SELECT range AS number FROM range(CAST(n AS BIGINT));

-- ---- ids and clocks ----

CREATE OR REPLACE MACRO {database}.now64() AS CAST(current_timestamp AS TIMESTAMP), (p) AS CAST(current_timestamp AS TIMESTAMP),
  (p, tz) AS CAST(current_timestamp AS TIMESTAMP);
CREATE OR REPLACE MACRO {database}.generateUUIDv4() AS gen_random_uuid(), (x) AS gen_random_uuid();
-- a stable 128-bit hash read as a UUID (ClickHouse: reinterpretAsUUID(sipHash128(x)); the bits differ)
CREATE OR REPLACE MACRO {database}.sipHash128(x) AS md5(CAST(x AS VARCHAR));
CREATE OR REPLACE MACRO {database}.reinterpretAsUUID(h) AS CAST(h AS UUID);
CREATE OR REPLACE MACRO {database}.leftPad(s, n, c) AS lpad(CAST(s AS VARCHAR), n, c);
-- in a select list both expand a list into rows
CREATE OR REPLACE MACRO {database}.arrayJoin(a) AS unnest(a);
CREATE OR REPLACE MACRO {database}.parseDateTime64BestEffortOrNull(s, p, tz) AS CAST(TRY_CAST(CAST(s AS VARCHAR) AS TIMESTAMPTZ) AS TIMESTAMP);

-- ---- bitmaps (a sorted list of the distinct values), URLs ----

CREATE OR REPLACE MACRO {database}.groupBitmapStateIf(x, c) AS list_sort(coalesce(list(DISTINCT x) FILTER (WHERE c), []));
CREATE OR REPLACE MACRO {database}.bitmapContains(b, x) AS list_contains(b, x);
CREATE OR REPLACE MACRO {database}.bitmapMax(b) AS coalesce(list_max(b), 0);
CREATE OR REPLACE MACRO {database}.bitmapCardinality(b) AS len(b);
CREATE OR REPLACE MACRO {database}.bitmapSubsetInRange(b, lo, hi) AS list_filter(b, lambda v: v >= lo AND v < hi);
CREATE OR REPLACE MACRO {database}.path(u) AS
  CASE WHEN regexp_matches(u, '^[A-Za-z][A-Za-z0-9+.-]*://')
    THEN regexp_extract(u, '^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*([^?#]*)', 1)
    ELSE regexp_extract(u, '^([^?#]*)', 1) END;

-- ---- JSON ----

-- top-level keys only, with ClickHouse's type names (shortcut: nested paths are not listed; walk json_structure if
-- the SQL editor's typed properties need them on DuckDB)
CREATE OR REPLACE MACRO {database}.JSONAllPathsWithTypes(j) AS
  map_from_entries(list_transform(coalesce(CASE WHEN json_valid(j) THEN json_keys(j) END, []), lambda k: {'key': k, 'value':
    CASE json_type(j, '$."' || replace(k, '"', '\"') || '"')
      WHEN 'BIGINT' THEN 'Int64' WHEN 'UBIGINT' THEN 'UInt64' WHEN 'DOUBLE' THEN 'Float64'
      WHEN 'VARCHAR' THEN 'String' WHEN 'BOOLEAN' THEN 'Bool' ELSE json_type(j, '$."' || replace(k, '"', '\"') || '"') END}));
-- json_valid first: a non-JSON value is '' like ClickHouse, never an error for the whole scan (CASE evaluates its
-- branches only on the rows that take them)
CREATE OR REPLACE MACRO {database}.JSONExtractString(j, k) AS
  CASE WHEN json_valid(j) THEN coalesce(json_extract_string(j, '$."' || k || '"'), '') ELSE '' END,
  (j) AS coalesce(CASE WHEN json_valid(j) THEN CASE WHEN json_type(j) = 'VARCHAR' THEN json_extract_string(j, '$') END END, '');
-- KetQL's user.properties and groups sugar: the JSON value as text, strings unquoted, NULL when unset. shortcut: the
-- ClickHouse type argument is ignored (builder refs read it through toString/toFloat64OrNull), type it if raw KetQL
-- needs typed user properties on DuckDB
CREATE OR REPLACE MACRO {database}.JSONExtract(j, t) AS CASE WHEN json_valid(j) THEN json_extract_string(j, '$') END;
-- (key, value) tuples of the top-level keys; the type argument is ClickHouse's and is read as text
CREATE OR REPLACE MACRO {database}.JSONExtractKeysAndValues(j, t) AS
  list_transform(coalesce(CASE WHEN json_valid(j) THEN json_keys(j) END, []),
    lambda k: row(k, json_extract_string(j, '$."' || k || '"')));
CREATE OR REPLACE MACRO {database}.intDiv(a, b) AS CAST(a // b AS BIGINT);
CREATE OR REPLACE MACRO {database}.groupUniqArrayArray(a) AS list_distinct(flatten(coalesce(list(a), [])));
CREATE OR REPLACE MACRO {database}.arrayFirstIndex(f, a) AS coalesce(list_position(list_transform(a, f), true), 0);

-- ---- math ----

-- the complementary error function (DuckDB has none): the Maclaurin series of erf below 2.5, Laplace's continued
-- fraction (100 levels, evaluated from the bottom) above; both well inside 1e-10 relative on doubles
CREATE OR REPLACE MACRO {database}._ket_erfc_pos(v) AS
  CASE WHEN v < 2.5
    THEN 1 - 2 / sqrt(pi()) * list_sum(list_transform(range(0, 60), lambda n:
      pow(-1, n) * pow(v, 2 * n + 1) / (gamma(n + 1) * (2 * n + 1))))
    ELSE exp(-v * v) / sqrt(pi()) / list_reduce(range(100, 0, -1), lambda t, k: v + (k / 2) / t, CAST(v AS DOUBLE))
  END;
CREATE OR REPLACE MACRO {database}.erfc(x) AS
  list_transform([CAST(x AS DOUBLE)], lambda v: CASE WHEN v < 0 THEN 2 - _ket_erfc_pos(-v) ELSE _ket_erfc_pos(v) END)[1];
-- log(1 + x) without the cancellation of a small x (DuckDB has no log1p): the series below 1e-4
CREATE OR REPLACE MACRO {database}.log1p(x) AS
  list_transform([CAST(x AS DOUBLE)], lambda _l1: CASE WHEN abs(_l1) < 1e-4
    THEN _l1 - _l1 * _l1 / 2 + _l1 * _l1 * _l1 / 3 - _l1 * _l1 * _l1 * _l1 / 4 ELSE ln(1 + _l1) END)[1];
-- the per-index population standard deviation of array rows (two passes over the group's rows, as exact as
-- ClickHouse's stable variant; shortcut: holds the group's arrays in memory, fine at DuckDB's single-node scale)
CREATE OR REPLACE MACRO {database}.stddevPopStableForEach(a) AS
  list_transform([coalesce(list(a), [])], lambda _sl:
    list_transform(range(1, coalesce(len(_sl[1]), 0) + 1), lambda _si:
      list_transform([list_transform(_sl, lambda _sr: CAST(_sr[_si] AS DOUBLE))], lambda _sc:
        list_transform([list_avg(_sc)], lambda _sm:
          sqrt(list_avg(list_transform(_sc, lambda _sx: (_sx - _sm) * (_sx - _sm)))))[1])[1]))[1];
-- ClickHouse's murmurHash3_32 (x86_32, seed 0) over the UTF-8 bytes, bit-exact (feature hashing buckets by it);
-- the bytes come from the hex text, 32-bit arithmetic is UBIGINT masked to 32 bits
CREATE OR REPLACE MACRO {database}._ket_rotl32(x, r) AS
  list_transform([CAST(x AS UBIGINT)], lambda _r32: ((_r32 << r) | (_r32 >> (32 - r))) & 4294967295)[1];
CREATE OR REPLACE MACRO {database}._ket_mm3k(k) AS
  (_ket_rotl32((CAST(k AS UBIGINT) * 3432918353) & 4294967295, 15) * 461845907) & 4294967295;
CREATE OR REPLACE MACRO {database}._ket_mm3fmix(h) AS
  list_transform([CAST(h AS UBIGINT)], lambda _f1:
    list_transform([(xor(_f1, _f1 >> 16) * 2246822507) & 4294967295], lambda _f2:
      list_transform([(xor(_f2, _f2 >> 13) * 3266489909) & 4294967295], lambda _f3: xor(_f3, _f3 >> 16))[1])[1])[1];
CREATE OR REPLACE MACRO {database}.murmurHash3_32(s) AS
  list_transform([hex(CAST(s AS VARCHAR))], lambda _mh:
    list_transform([list_transform(range(0, strlen(_mh) // 2), lambda _mi:
        CAST((instr('0123456789ABCDEF', substr(_mh, 2 * _mi + 1, 1)) - 1) * 16
          + instr('0123456789ABCDEF', substr(_mh, 2 * _mi + 2, 1)) - 1 AS UBIGINT))],
      lambda _mb: _ket_mm3fmix(xor(xor(
        list_reduce(range(0, len(_mb) // 4), lambda _ma, _mj:
          (_ket_rotl32(xor(_ma, _ket_mm3k(_mb[4 * _mj + 1] | (_mb[4 * _mj + 2] << 8) | (_mb[4 * _mj + 3] << 16)
            | (_mb[4 * _mj + 4] << 24))), 13) * 5 + 3864292196) & 4294967295, CAST(0 AS UBIGINT)),
        CASE WHEN len(_mb) % 4 = 0 THEN CAST(0 AS UBIGINT)
          ELSE _ket_mm3k(list_reduce(list_reverse(_mb[len(_mb) - len(_mb) % 4 + 1:]), lambda _mt, _mx:
            (_mt << 8) | _mx, CAST(0 AS UBIGINT))) END),
        CAST(len(_mb) AS UBIGINT))))[1])[1];
-- ClickHouse's sumMap(keys, values): (sorted keys, their sums), keys whose sum is 0 left out like ClickHouse
CREATE OR REPLACE MACRO {database}.sumMap(ks, vs) AS
  list_transform([row(flatten(list(ks)), flatten(list(vs)))], lambda _sm:
    list_transform([list_filter(list_transform(list_sort(list_distinct(_sm[1])), lambda _sk:
        row(_sk, list_sum(list_filter(_sm[2], lambda _sv, _si: _sm[1][_si] = _sk)))), lambda _se: _se[2] != 0)],
      lambda _sl: row(list_transform(_sl, lambda _sa: _sa[1]), list_transform(_sl, lambda _sb: _sb[2])))[1])[1];
-- the property paths of a group of JSON values and the ClickHouse type names each holds: top-level keys and, inside
-- an object, `key.inner` like ClickHouse's JSON paths (shortcut: two levels; deeper objects are one 'JSON' path)
CREATE OR REPLACE MACRO {database}._ket_ch_json_type(t) AS
  CASE t WHEN 'BIGINT' THEN 'Int64' WHEN 'UBIGINT' THEN 'UInt64' WHEN 'DOUBLE' THEN 'Float64'
    WHEN 'VARCHAR' THEN 'String' WHEN 'BOOLEAN' THEN 'Bool' WHEN 'ARRAY' THEN 'Array(Nullable(String))'
    WHEN 'NULL' THEN NULL ELSE 'JSON' END;
CREATE OR REPLACE MACRO {database}._ket_json_key(k) AS '"' || replace(k, '"', '\"') || '"';
CREATE OR REPLACE MACRO {database}._ket_json_leaves(j) AS
  flatten(list_transform(coalesce(json_keys(j), []), lambda k:
    CASE WHEN json_type(j, '$.' || _ket_json_key(k)) = 'OBJECT'
      THEN list_transform(coalesce(json_keys(j, '$.' || _ket_json_key(k)), []), lambda k2:
        {'k': k || '.' || k2, 't': _ket_ch_json_type(json_type(j, '$.' || _ket_json_key(k) || '.' || _ket_json_key(k2)))})
      ELSE [{'k': k, 't': _ket_ch_json_type(json_type(j, '$.' || _ket_json_key(k)))}] END));
CREATE OR REPLACE MACRO {database}.distinctJSONPathsAndTypes(j) AS
  list_transform([flatten(list(_ket_json_leaves(j)))], lambda ps:
    map_from_entries(list_transform(list_distinct(list_transform(ps, lambda p: p['k'])), lambda key:
      {'key': key, 'value': list_sort(list_distinct(list_transform(
        list_filter(ps, lambda p: p['k'] = key AND p['t'] IS NOT NULL), lambda p: p['t'])))})))[1];
-- the value at x's position in `from`, else `default` (or x itself)
CREATE OR REPLACE MACRO {database}.transform(x, f, t, d) AS coalesce(t[list_position(f, x)], d),
  (x, f, t) AS coalesce(t[list_position(f, x)], x);
