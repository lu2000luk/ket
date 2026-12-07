-- Ad spend (22 §9, §23.1, R-41/R-41b, #422): one row per spend source, platform reporting day and object
-- (campaign, ad group, ad; '' above the source's level), written by Ket.AdSpend from API syncs, uploads, sheets
-- and script upserts. A write gives all its rows one new version: same-key rows replace by version (queries read
-- FINAL) and a restated window then deletes the source's older-version rows of the window, so rows a platform no
-- longer reports go too. Money is micros: spend_micros and platform_conversion_value_micros in the account
-- currency, *_reporting_micros in the env's reporting currency at import (ad_spend.recompute_fx rewrites them).
-- A key column without a platform id holds `name:<name>` (uploads with names only), so names never collapse.
-- ket:sql_exposed: true
-- ket:dsr exempt=no-subject-data (campaign-level spend from ad platforms; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.ad_spend {on_cluster}
(
  env_id UUID, source_id UUID, date Date, campaign_id String, ad_group_id String, ad_id String,
  platform LowCardinality(String), account_id String, campaign_name String, ad_group_name String,
  utm_source LowCardinality(String), utm_medium LowCardinality(String), utm_campaign String, utm_content String,
  utm_term String, currency LowCardinality(String), spend_micros Int64, spend_reporting_micros Int64,
  impressions UInt64, clicks UInt64, platform_conversions Float64, platform_conversion_value_micros Int64,
  platform_conversion_value_reporting_micros Int64, imported_at DateTime64(3, 'UTC'), version UInt64
)
ENGINE = {engine}ReplacingMergeTree(version)
PARTITION BY toYYYYMM(date)
ORDER BY (env_id, source_id, date, campaign_id, ad_group_id, ad_id)
SETTINGS non_replicated_deduplication_window = 1000;
