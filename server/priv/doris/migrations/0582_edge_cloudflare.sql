-- Doris twin of priv/ch/migrations/0582_edge_cloudflare.sql (11 §6.1). The columns are in the edge_http_logs CREATE of
-- 0567; these add them to a database created before (one column per statement, 11 §4.5).
ALTER TABLE {database}.edge_http_logs ADD COLUMN `cache_status` STRING;
ALTER TABLE {database}.edge_http_logs ADD COLUMN `security_action` STRING;
ALTER TABLE {database}.edge_http_logs ADD COLUMN `worker_script` STRING;
