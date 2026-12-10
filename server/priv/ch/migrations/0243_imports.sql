-- Analytics imports (12 §9.3, R-30, #243): `events.source` says who collected an event: `sdk` (Ket's SDKs and every
-- other Ket path, the default) or `import:<kind>` (an import integration: `import:posthog`, later `import:umami`,
-- `import:matomo`), so insights can count one source at a time (12 §9.4 primary analytics source) and ingest stats
-- split "what Ket collected" from "what Ket was sent".
ALTER TABLE {database}.events {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT 'sdk';

-- ket:cluster_only
ALTER TABLE {database}.events_dist {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT 'sdk';

-- Aggregates of sources without raw events (12 §9.3: Plausible, Cap, Matomo without the Visits Log, Uptime Kuma ping
-- series): one value per integration, metric, dimensions and bucket. A re-polled bucket replaces the earlier value
-- by version (queries read FINAL). As built: `dims` is canonical JSON text (keys sorted, `{}` for none) instead of a
-- Map, because a Map cannot be part of a ClickHouse sort key or a DuckDB/Doris primary key.
-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregates per metric and dimension from other analytics tools; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.imported_aggregates {on_cluster}
(
  env_id UUID, integration_id String, source LowCardinality(String), metric LowCardinality(String),
  bucket_start DateTime64(3, 'UTC'), bucket_seconds UInt32, dims String, value Float64, version UInt64
)
ENGINE = {engine}ReplacingMergeTree(version)
PARTITION BY toYYYYMM(bucket_start)
ORDER BY (env_id, integration_id, metric, dims, bucket_start);
