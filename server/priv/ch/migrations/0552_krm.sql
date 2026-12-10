-- KRM storage (26 §12, #552): machine metrics from KetResourceMonitor agents, written through the edge WAL by the
-- krm_samples and krm_series batchers (Ket.Krm.Ingest, Ket.Ingest.Rows) and rolled up each minute by Ket.Krm.Rollup.
-- monitor_id is the krm_ monitor; series_hash is the agent's SipHash-1-3 over the name and the sorted labels
-- (monitor label included); labels drop `monitor` (that is monitor_id). Each row carries its own retention in hours
-- (retention_h: raw per metric, rollups per resolution, from the monitor's config) and expires by it. Re-written rows
-- replace by key: samples by (series, ts), rollups by (res, series, bucket) on version, series on last_seen.

-- Raw points (skew-corrected agent time). value is the gauge, the cumulative counter or a window's avg; v_min,
-- v_max and v_p95 only for locally aggregated windows; v_count is 1 when not aggregated.
-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_samples {on_cluster}
(
  env_id UUID, monitor_id UUID, metric LowCardinality(String), series_hash UInt64, ts DateTime64(3, 'UTC'),
  labels Map(String, String), kind LowCardinality(String), value Float64,
  v_min Nullable(Float64), v_max Nullable(Float64), v_p95 Nullable(Float64), v_count UInt32,
  retention_h UInt32
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (env_id, monitor_id, metric, series_hash, ts)
TTL toDateTime(least(ts + toIntervalHour(retention_h), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;

-- Rollups at res 60, 3600 and 86400 seconds; ts is the bucket start. v_first / v_last are the first and last value
-- in the bucket (counter increase); v_p95 is exact at 1 m from raw points (approx = 1 when only window p95s were
-- there), from hist above. hist is a 128-bucket relative-error sketch (Ket.Krm.Sketch: bucket i counts values in
-- (γ^(hist_offset+i-1), γ^(hist_offset+i)], γ = 1.02/0.98; bucket 0 also counts values ≤ 0), merged after aligning
-- hist_offset. A re-roll writes a higher version.
-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_rollups {on_cluster}
(
  env_id UUID, monitor_id UUID, res UInt32, metric LowCardinality(String), series_hash UInt64,
  ts DateTime64(3, 'UTC'), labels Map(String, String), kind LowCardinality(String),
  v_min Float64, v_max Float64, v_sum Float64, v_count UInt64, v_first Float64, v_last Float64, v_p95 Float64,
  approx UInt8, hist Array(UInt32), hist_offset Int32, retention_h UInt32, version UInt64
)
ENGINE = {engine}ReplacingMergeTree(version)
PARTITION BY (res, toYYYYMM(ts))
ORDER BY (env_id, monitor_id, res, metric, series_hash, ts)
TTL toDateTime(least(ts + toIntervalHour(retention_h), toDateTime64(4294967295, 3, 'UTC')));

-- The series catalog the label and series reads use, written once per series and hour by the ingest node; it lives
-- as long as the series' longest-kept level.
-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_series {on_cluster}
(
  env_id UUID, metric LowCardinality(String), series_hash UInt64, monitor_id UUID, labels Map(String, String),
  kind LowCardinality(String), unit LowCardinality(String), first_seen DateTime64(3, 'UTC'),
  last_seen DateTime64(3, 'UTC'), retention_h UInt32
)
ENGINE = {engine}ReplacingMergeTree(last_seen)
ORDER BY (env_id, metric, series_hash)
TTL toDateTime(least(last_seen + toIntervalHour(retention_h), toDateTime64(4294967295, 3, 'UTC')));

-- 26 §7.4: KRM logs live in otel_logs with source = 'krm' (0397 gives every other row 'otlp'; this ALTER is a no-op after it).
ALTER TABLE {database}.otel_logs {on_cluster} ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT '';
