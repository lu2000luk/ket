-- 02 §3.3: `$app_namespace` (bundle id / application id) is a promoted context key like `$app_version`.
ALTER TABLE {database}.events {on_cluster} ADD COLUMN IF NOT EXISTS app_namespace LowCardinality(String) AFTER app_build;
