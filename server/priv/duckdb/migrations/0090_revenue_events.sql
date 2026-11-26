-- DuckDB schema of priv/ch/migrations/0090_revenue_events.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.revenue_events
(
  "env_id"                  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "source_id"               VARCHAR DEFAULT '',
  "provider"                VARCHAR DEFAULT '',
  "event_key"               VARCHAR DEFAULT '',
  "kind"                    VARCHAR DEFAULT '',
  "ts"                      TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "user_id"                 UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"             VARCHAR DEFAULT '',
  "customer_id"             VARCHAR DEFAULT '',
  "subscription_id"         VARCHAR DEFAULT '',
  "transaction_id"          VARCHAR DEFAULT '',
  "product"                 VARCHAR DEFAULT '',
  "plan"                    VARCHAR DEFAULT '',
  "interval"                VARCHAR DEFAULT '',
  "interval_count"          USMALLINT DEFAULT 0,
  "quantity"                UINTEGER DEFAULT 0,
  "currency"                VARCHAR DEFAULT '',
  "amount_micros"           BIGINT DEFAULT 0,
  "reporting_currency"      VARCHAR DEFAULT '',
  "reporting_amount_micros" BIGINT DEFAULT 0,
  "has_mrr"                 UTINYINT DEFAULT 0,
  "mrr_micros"              BIGINT DEFAULT 0,
  "status"                  VARCHAR DEFAULT '',
  "is_trial"                UTINYINT DEFAULT 0,
  "period_start"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "period_end"              TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "country"                 VARCHAR DEFAULT '',
  "platform"                VARCHAR DEFAULT '',
  "properties"              VARCHAR DEFAULT '',
  "received_at"             TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "version"                 UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "source_id", "event_key")
);
