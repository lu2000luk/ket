-- DuckDB schema of priv/ch/migrations/0116_deliveries.sql (11 §6.1). No ART index (like 0258's request_traces):
-- reads are bounded by env_id and a ts range, the zonemaps of the insertion-ordered row groups prune them; the
-- Janitor expires rows per retention_days.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.deliveries
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "delivery_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "channel"             VARCHAR DEFAULT '',
  "provider"            VARCHAR DEFAULT '',
  "connection_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "template_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "template_version"    UINTEGER DEFAULT 0,
  "journey_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "journey_version"     UINTEGER DEFAULT 0,
  "node_id"             VARCHAR DEFAULT '',
  "topic"               VARCHAR DEFAULT '',
  "category"            VARCHAR DEFAULT '',
  "source"              VARCHAR DEFAULT '',
  "status"              VARCHAR DEFAULT '',
  "reason"              VARCHAR DEFAULT '',
  "provider_message_id" VARCHAR DEFAULT '',
  "cost_micros"         BIGINT DEFAULT 0,
  "retention_days"      USMALLINT DEFAULT 0,
  "run_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "variant"             VARCHAR DEFAULT '',
  "link_index"          USMALLINT DEFAULT 0,
  "machine_open"        BOOLEAN DEFAULT false
);
