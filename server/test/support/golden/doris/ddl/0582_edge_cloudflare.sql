ALTER TABLE ket.edge_http_logs ADD COLUMN `cache_status` STRING

-- next statement
ALTER TABLE ket.edge_http_logs ADD COLUMN `security_action` STRING

-- next statement
ALTER TABLE ket.edge_http_logs ADD COLUMN `worker_script` STRING
