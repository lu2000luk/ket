-- AI semantic response cache (04 §8.8, §25.8, #167): one row per stored response. partition is the hex sha256 of
-- (provider, upstream model, format, stream, scope user, the body without its turns, the turns before the last user
-- message), embedding the vector of that last user message; a lookup scans one (env_id, partition) range with
-- cosineDistance (exact; partitions are small, and an HNSW index needs one fixed dimension per table). value is the
-- base64 of the zstd'd cached response. Rows expire at expires_at (lookups filter it, the TTL drops them).
-- ket:sql_exposed: false
-- ket:dsr subject_columns=app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_semantic_cache {on_cluster}
(
  env_id      UUID,
  partition   String,
  model       String,
  app_user_id String,
  embedding   Array(Float32),
  value       String CODEC(ZSTD(3)),
  created_at  DateTime64(3, 'UTC'),
  expires_at  DateTime64(3, 'UTC')
)
ENGINE = {engine}MergeTree
ORDER BY (env_id, partition, created_at)
TTL toDateTime(expires_at) + INTERVAL 1 HOUR;
