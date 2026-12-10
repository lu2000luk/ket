-- node metrics raw
SELECT toStartOfMinute(krm_samples.timestamp) AS minute, krm_samples.monitor_id AS monitor_id, avg(krm_samples.value) AS avg, min(krm_samples.value) AS min, max(krm_samples.value) AS max
FROM krm_samples
WHERE krm_samples.metric = 'system.cpu.utilization' AND krm_samples.timestamp >= (now64() - INTERVAL 24 HOUR)
GROUP BY toStartOfMinute(krm_samples.timestamp), krm_samples.monitor_id
ORDER BY minute ASC
LIMIT 10000



-- next statement
-- node metrics 1h of a monitor
SELECT toStartOfHour(krm_rollups.timestamp) AS hour, krm_rollups.monitor_id AS monitor_id, avg(krm_rollups.v_avg) AS avg, min(krm_rollups.v_min) AS min, max(krm_rollups.v_max) AS max
FROM krm_rollups
WHERE krm_rollups.metric = 'system.cpu.utilization' AND krm_rollups.timestamp >= (now64() - INTERVAL 168 HOUR) AND krm_rollups.res = 3600 AND krm_rollups.monitor_id IN ({p0:UUID})
GROUP BY toStartOfHour(krm_rollups.timestamp), krm_rollups.monitor_id
ORDER BY hour ASC
LIMIT 10000
-- p0 = "00000000-0000-0000-0000-000000000002"


-- next statement
-- a series with its samples
SELECT krm_series.metric, krm_series.monitor_id, their_samples.count, their_samples.peak
FROM krm_series
LEFT JOIN (SELECT series_hash, toNullable(count()) AS count, toNullable(max(value)) AS peak FROM krm_samples WHERE timestamp >= (now64() - INTERVAL 1 DAY) GROUP BY series_hash) AS their_samples USING (series_hash)
WHERE krm_series.metric = 'system.cpu.utilization'


