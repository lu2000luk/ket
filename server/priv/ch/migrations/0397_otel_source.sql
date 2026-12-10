-- Observability imports (21 §4.2, R-40, #397): who an OTel row came from. `source` is `otlp` (the receiver, the
-- default), `import:<kind>` (a pull or backfill of an observability integration: `import:jaeger`, `import:tempo`
-- ...), later `peer:<name>` (Ket-to-Ket, #411) and `sdk:<platform>` (zero-config SDK tracing); `integration_id` is
-- the importing install (`int_` id as a UUID; zero for `otlp`). No sort key changes: reads filter `source` through
-- a set index. otel_traces carries the trace's `source` (max over its spans: one source per trace in practice).
ALTER TABLE {database}.otel_spans {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT 'otlp';

ALTER TABLE {database}.otel_spans {on_cluster} ADD COLUMN IF NOT EXISTS integration_id UUID;

ALTER TABLE {database}.otel_spans {on_cluster} ADD INDEX IF NOT EXISTS idx_source source TYPE set(100) GRANULARITY 4;

ALTER TABLE {database}.otel_logs {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT 'otlp';

ALTER TABLE {database}.otel_logs {on_cluster} ADD COLUMN IF NOT EXISTS integration_id UUID;

ALTER TABLE {database}.otel_logs {on_cluster} ADD INDEX IF NOT EXISTS idx_source source TYPE set(100) GRANULARITY 4;

ALTER TABLE {database}.otel_metrics {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT 'otlp';

ALTER TABLE {database}.otel_metrics {on_cluster} ADD COLUMN IF NOT EXISTS integration_id UUID;

ALTER TABLE {database}.otel_metrics {on_cluster} ADD INDEX IF NOT EXISTS idx_source source TYPE set(100) GRANULARITY 4;

ALTER TABLE {database}.otel_traces {on_cluster} ADD COLUMN IF NOT EXISTS source SimpleAggregateFunction(max, String);

DROP VIEW IF EXISTS {database}.otel_traces_mv {on_cluster};

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.otel_traces_mv {on_cluster} TO {database}.otel_traces AS
SELECT e.env_id AS env_id, toDate(e.ts) AS day, e.trace_id AS trace_id, e.user_id AS user_id,
       min(e.ts) AS start_ts, max(e.end_ts) AS end_ts,
       argMinStateIf(e.service_name, e.ts, e.parent_span_id = '') AS root_service,
       argMinStateIf(e.name, e.ts, e.parent_span_id = '') AS root_name,
       count() AS span_count, countIf(e.status_code = 2) AS error_count,
       max(e.retention_days) AS retention_days, max(toString(e.source)) AS source
FROM {database}.otel_spans AS e
GROUP BY env_id, day, trace_id, user_id;
