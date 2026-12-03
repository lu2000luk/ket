WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(countIf(k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "view"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, s0
FROM (
  SELECT r, c, toFloat64(sum(v0)) AS s0
  FROM (
    SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(count(DISTINCT u) FILTER (WHERE k0))) AS v0
    FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, toRelativeDayNum(ts, {tz:String}) AS dd, ket_canon(user_id) AS u, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
    ) GROUP BY o, r, c
  ) GROUP BY ROLLUP(c, r) HAVING c IS NOT NULL
  UNION ALL
  SELECT r, NULL AS c, toFloat64(sum(v0)) AS s0
  FROM (
    SELECT dd, r, if(countIf(k0) = 0, 0, toFloat64(count(DISTINCT u) FILTER (WHERE k0))) AS v0
    FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, toRelativeDayNum(ts, {tz:String}) AS dd, ket_canon(user_id) AS u, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
    ) GROUP BY dd, r
  ) GROUP BY ROLLUP(r)
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "view"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, s0
FROM (
  SELECT r, c, toFloat64(sum(v0)) AS s0
  FROM (
    SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(count(DISTINCT u) FILTER (WHERE k0 AND u != toUUID('00000000-0000-0000-0000-000000000000')))) AS v0
    FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, toRelativeDayNum(ts, {tz:String}) AS dd, session_id AS u, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
    ) GROUP BY o, r, c
  ) GROUP BY ROLLUP(c, r) HAVING c IS NOT NULL
  UNION ALL
  SELECT r, NULL AS c, toFloat64(sum(v0)) AS s0
  FROM (
    SELECT dd, r, if(countIf(k0) = 0, 0, toFloat64(count(DISTINCT u) FILTER (WHERE k0 AND u != toUUID('00000000-0000-0000-0000-000000000000')))) AS v0
    FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, toRelativeDayNum(ts, {tz:String}) AS dd, session_id AS u, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
    ) GROUP BY dd, r
  ) GROUP BY ROLLUP(r)
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "view"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(sumIf(x, k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) AS x, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "buy"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(avgIf(x, k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) AS x, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "buy"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(minIf(x, k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) AS x, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "buy"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(maxIf(x, k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) AS x, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "buy"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 28) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(quantileIf(0.9)(x, k0))) AS v0
  FROM (
  SELECT toRelativeDayNum(ts, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts), 3600) AS o, ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) AS x, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "buy"
-- tz = "Europe/Rome"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
-- setting group_by_use_nulls = 1
