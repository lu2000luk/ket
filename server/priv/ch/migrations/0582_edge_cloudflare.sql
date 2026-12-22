-- Cloudflare HTTP requests in edge_http_logs (28 §11.1, §20, R-47, #582), next to Railway's: rows with
-- edge_kind = 'cloudflare' from Logpush (Ket.Cloudflare.Logpush), edge_request_id = the ray id. cache_status is
-- Cloudflare's CacheCacheStatus, security_action the action of the rule that ended the request (block, challenge, ...)
-- and worker_script the worker that ran; all three are empty for Railway.
ALTER TABLE {database}.edge_http_logs {on_cluster}
  ADD COLUMN IF NOT EXISTS cache_status LowCardinality(String) DEFAULT '',
  ADD COLUMN IF NOT EXISTS security_action LowCardinality(String) DEFAULT '',
  ADD COLUMN IF NOT EXISTS worker_script String DEFAULT '';
