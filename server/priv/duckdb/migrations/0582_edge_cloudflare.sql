-- DuckDB twin of priv/ch/migrations/0582_edge_cloudflare.sql (11 §6.1). The columns are in the CREATE of
-- edge_http_logs in 0567 (a DuckDB database starts at the final schema); these add them to a database created before.
ALTER TABLE {database}.edge_http_logs ADD COLUMN IF NOT EXISTS "cache_status" VARCHAR DEFAULT '';
ALTER TABLE {database}.edge_http_logs ADD COLUMN IF NOT EXISTS "security_action" VARCHAR DEFAULT '';
ALTER TABLE {database}.edge_http_logs ADD COLUMN IF NOT EXISTS "worker_script" VARCHAR DEFAULT '';
