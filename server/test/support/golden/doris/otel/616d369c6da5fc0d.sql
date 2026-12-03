SELECT cast(uuid AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), level, exception_type, message, cast(issue_id AS STRING)
FROM ket.crash_occurrences
WHERE env_id = {env:UUID} AND trace_id = {trace:String}
ORDER BY ts LIMIT 100

-- env = "00000000-0000-0000-0000-000000000001"
-- trace = "5b8efff798038103d269b633813fc60c"

