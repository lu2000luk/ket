-- DuckDB schema of priv/ch/migrations/0422_ad_spend.sql (11 §6.1): the ClickHouse sort key is the primary key, so
-- a write upserts by version like the ReplacingMergeTree.

-- ket:sql_exposed: true
-- ket:dsr exempt=no-subject-data (campaign-level spend from ad platforms; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.ad_spend
(
  "env_id"                                     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "source_id"                                  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "date"                                       DATE DEFAULT '1970-01-01',
  "campaign_id"                                VARCHAR DEFAULT '',
  "ad_group_id"                                VARCHAR DEFAULT '',
  "ad_id"                                      VARCHAR DEFAULT '',
  "platform"                                   VARCHAR DEFAULT '',
  "account_id"                                 VARCHAR DEFAULT '',
  "campaign_name"                              VARCHAR DEFAULT '',
  "ad_group_name"                              VARCHAR DEFAULT '',
  "utm_source"                                 VARCHAR DEFAULT '',
  "utm_medium"                                 VARCHAR DEFAULT '',
  "utm_campaign"                               VARCHAR DEFAULT '',
  "utm_content"                                VARCHAR DEFAULT '',
  "utm_term"                                   VARCHAR DEFAULT '',
  "currency"                                   VARCHAR DEFAULT '',
  "spend_micros"                               BIGINT DEFAULT 0,
  "spend_reporting_micros"                     BIGINT DEFAULT 0,
  "impressions"                                UBIGINT DEFAULT 0,
  "clicks"                                     UBIGINT DEFAULT 0,
  "platform_conversions"                       DOUBLE DEFAULT 0,
  "platform_conversion_value_micros"           BIGINT DEFAULT 0,
  "platform_conversion_value_reporting_micros" BIGINT DEFAULT 0,
  "imported_at"                                TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "version"                                    UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "source_id", "date", "campaign_id", "ad_group_id", "ad_id")
);
