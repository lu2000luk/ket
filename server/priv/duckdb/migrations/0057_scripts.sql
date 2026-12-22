-- DuckDB schema of priv/ch/migrations/0057_scripts.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.script_invocations
(
  "env_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "inv_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "script_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "version_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "deployment_id" UUID,
  "hook"          VARCHAR DEFAULT '',
  "hook_class"    ENUM('sync', 'background', 'durable') DEFAULT 'sync',
  "runtime"       ENUM('js', 'elixir', 'external') DEFAULT 'js',
  "trigger_id"    VARCHAR DEFAULT '',
  "user_id"       UUID,
  "status"        ENUM('ok', 'error', 'timeout', 'rejected', 'shed', 'circuit_open', 'killed', 'filtered', 'effect_rejected') DEFAULT 'ok',
  "error_name"    VARCHAR DEFAULT '',
  "error_message" VARCHAR DEFAULT '',
  "error_frame"   VARCHAR DEFAULT '',
  "wall_us"       UINTEGER DEFAULT 0,
  "queue_us"      UINTEGER DEFAULT 0,
  "cpu_us"        UINTEGER,
  "bridge_calls"  USMALLINT DEFAULT 0,
  "bridge_us"     UINTEGER DEFAULT 0,
  "effects"       USMALLINT DEFAULT 0,
  "attempt"       UTINYINT DEFAULT 0,
  "cold"          BOOLEAN DEFAULT false,
  "node"          VARCHAR DEFAULT '',
  "proc"          UTINYINT DEFAULT 0,
  "log_lines"     USMALLINT DEFAULT 0,
  "ctx_ref"       VARCHAR DEFAULT '',
  "request_id"    VARCHAR DEFAULT '',
  "cache"         VARCHAR DEFAULT '',
  "external_ref"  VARCHAR DEFAULT ''
);

-- ket:sql_exposed: false
-- ket:dsr exempt=no-user-column (erased by inv_id with the subject script_invocations, store ch:script_invocations, lines expire after 7 days)
CREATE TABLE IF NOT EXISTS {database}.script_logs
(
  "env_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"         TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "inv_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "script_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "version_id" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "seq"        USMALLINT DEFAULT 0,
  "level"      ENUM('debug', 'info', 'warn', 'error') DEFAULT 'debug',
  "message"    VARCHAR DEFAULT '',
  "attrs"      VARCHAR DEFAULT ''
);
