-- 03 §14.1: one row per script handler invocation (filtered ones aggregated per minute: trigger_id '' and the
-- count in `effects`), written by `Ket.Scripts.Observe.Writer`. ctx_ref is the `Ket.Storage` key of the captured
-- ctx snapshot (03 §14.3) or ''. Script logs and ctx captures can hold end-user data: not in the SQL editor.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.script_invocations {on_cluster}
(
  env_id        UUID,
  ts            DateTime64(3, 'UTC'),
  inv_id        UUID,
  script_id     UUID,
  version_id    UUID,
  deployment_id Nullable(UUID),
  hook          LowCardinality(String),
  hook_class    Enum8('sync' = 1, 'background' = 2, 'durable' = 3),
  runtime       Enum8('js' = 1, 'elixir' = 2),
  trigger_id    String,
  user_id       Nullable(UUID),
  status        Enum8('ok' = 1, 'error' = 2, 'timeout' = 3, 'rejected' = 4, 'shed' = 5,
                      'circuit_open' = 6, 'killed' = 7, 'filtered' = 8, 'effect_rejected' = 9),
  error_name    LowCardinality(String),
  error_message String CODEC(ZSTD(3)),
  error_frame   String CODEC(ZSTD(3)),
  wall_us       UInt32,
  queue_us      UInt32,
  cpu_us        Nullable(UInt32),
  bridge_calls  UInt16,
  bridge_us     UInt32,
  effects       UInt16,
  attempt       UInt8,
  cold          Bool,
  node          LowCardinality(String),
  proc          UInt8,
  log_lines     UInt16,
  ctx_ref       String,
  request_id    String,
  INDEX idx_inv inv_id TYPE bloom_filter(0.001) GRANULARITY 4,
  INDEX idx_trigger trigger_id TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter(0.01) GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, script_id, hook, ts)
TTL toDateTime(ts) + INTERVAL 30 DAY
SETTINGS non_replicated_deduplication_window = 1000;

-- 03 §14.1, §14.2: script log lines (≤ 4 KB each) and, as `level = debug` lines with `attrs.spans`, the bridge
-- spans of each invocation. Messages and attrs are scrubbed of secret-looking values before they are stored.
-- ket:sql_exposed: false
-- ket:dsr exempt=no-user-column (erased by inv_id with the subject script_invocations, store ch:script_invocations, lines expire after 7 days)
CREATE TABLE IF NOT EXISTS {database}.script_logs {on_cluster}
(
  env_id      UUID,
  ts          DateTime64(3, 'UTC'),
  inv_id      UUID,
  script_id   UUID,
  version_id  UUID,
  seq         UInt16,
  level       Enum8('debug' = 1, 'info' = 2, 'warn' = 3, 'error' = 4),
  message     String CODEC(ZSTD(3)),
  attrs       String CODEC(ZSTD(3)),
  INDEX idx_inv inv_id TYPE bloom_filter(0.001) GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (env_id, script_id, ts, inv_id, seq)
TTL toDateTime(ts) + INTERVAL 7 DAY
SETTINGS non_replicated_deduplication_window = 1000;
