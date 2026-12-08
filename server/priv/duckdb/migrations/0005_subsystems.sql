-- DuckDB schema of priv/ch/migrations/0005_subsystems.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.crash_occurrences
(
  "env_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "uuid"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "issue_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "fingerprint"       BLOB,
  "user_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"       VARCHAR DEFAULT '',
  "session_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "device_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "client_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "release"           VARCHAR DEFAULT '',
  "platform"          VARCHAR DEFAULT '',
  "level"             VARCHAR DEFAULT '',
  "priority"          UTINYINT DEFAULT 0,
  "handled"           UTINYINT DEFAULT 0,
  "exception_type"    VARCHAR DEFAULT '',
  "message"           VARCHAR DEFAULT '',
  "frames"            VARCHAR DEFAULT '',
  "os"                VARCHAR DEFAULT '',
  "os_version"        VARCHAR DEFAULT '',
  "device_model"      VARCHAR DEFAULT '',
  "app_version"       VARCHAR DEFAULT '',
  "country_code"      VARCHAR DEFAULT '',
  "dump_key"          VARCHAR DEFAULT '',
  "symbolicated"      UTINYINT DEFAULT 0,
  "properties"        JSON DEFAULT '{}',
  "received_at"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_days"    USMALLINT DEFAULT 0,
  "payload"           BLOB DEFAULT '',
  "identity_verified" UTINYINT DEFAULT 0,
  "trace_id"          VARCHAR DEFAULT '',
  PRIMARY KEY ("env_id", "issue_id", "uuid")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback
(
  "env_id"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                 TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "uuid"               UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"        VARCHAR DEFAULT '',
  "session_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "client_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "source"             VARCHAR DEFAULT '',
  "survey_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "question_id"        VARCHAR DEFAULT '',
  "rating"             SMALLINT DEFAULT 0,
  "rating_scale"       UTINYINT DEFAULT 0,
  "sentiment_value"    VARCHAR DEFAULT '',
  "sentiment_score"    FLOAT,
  "text"               VARCHAR DEFAULT '',
  "tags"               VARCHAR[] DEFAULT [],
  "ai_conversation_id" VARCHAR DEFAULT '',
  "ai_message_id"      VARCHAR DEFAULT '',
  "estimated"          UTINYINT DEFAULT 0,
  "confidence"         FLOAT DEFAULT 0,
  "attachment_keys"    VARCHAR[] DEFAULT [],
  "properties"         JSON DEFAULT '{}',
  "received_at"        TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_days"     USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "uuid")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_requests
(
  "env_id"                 UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                     TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "uuid"                   UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "conversation_id"        VARCHAR DEFAULT '',
  "message_id"             VARCHAR DEFAULT '',
  "user_id"                UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "app_user_id"            VARCHAR DEFAULT '',
  "client_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "virtual_key_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "provider"               VARCHAR DEFAULT '',
  "provider_connection_id" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "requested_model"        VARCHAR DEFAULT '',
  "model_alias"            VARCHAR DEFAULT '',
  "resolved_model"         VARCHAR DEFAULT '',
  "route_reason"           VARCHAR DEFAULT '',
  "status"                 VARCHAR DEFAULT '',
  "http_status"            USMALLINT DEFAULT 0,
  "error_code"             VARCHAR DEFAULT '',
  "stream"                 UTINYINT DEFAULT 0,
  "input_tokens"           UINTEGER DEFAULT 0,
  "output_tokens"          UINTEGER DEFAULT 0,
  "cache_read_tokens"      UINTEGER DEFAULT 0,
  "cache_write_tokens"     UINTEGER DEFAULT 0,
  "reasoning_tokens"       UINTEGER DEFAULT 0,
  "cost_micros"            BIGINT DEFAULT 0,
  "latency_ms"             UINTEGER DEFAULT 0,
  "ttft_ms"                UINTEGER DEFAULT 0,
  "upstream_ms"            UINTEGER DEFAULT 0,
  "cache"                  ENUM('none', 'provider_hit', 'exact_hit') DEFAULT 'none',
  "prompt_hash"            BLOB,
  "body_key"               VARCHAR DEFAULT '',
  "properties"             JSON DEFAULT '{}',
  "received_at"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_days"         USMALLINT DEFAULT 0,
  "key_id"                 UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "key_kind"               VARCHAR DEFAULT '',
  "alias_id"               UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "origin"                 VARCHAR DEFAULT 'app',
  "purpose"                VARCHAR DEFAULT '',
  "api_type"               VARCHAR DEFAULT '',
  "model_kind"             VARCHAR DEFAULT 'chat',
  "ingress_format"         VARCHAR DEFAULT '',
  "egress_format"          VARCHAR DEFAULT '',
  "translated"             UTINYINT DEFAULT 0,
  "attempts"               UTINYINT DEFAULT 0,
  "abort_action"           VARCHAR DEFAULT '',
  "finish_reason"          VARCHAR DEFAULT '',
  "ket_overhead_us"        UINTEGER DEFAULT 0,
  "tokens_cache_write_5m"  UINTEGER DEFAULT 0,
  "tokens_cache_write_1h"  UINTEGER DEFAULT 0,
  "usage_estimated"        UTINYINT DEFAULT 0,
  "upstream_cost_micros"   UBIGINT,
  "client"                 VARCHAR DEFAULT '',
  "trace_id"               VARCHAR DEFAULT '',
  "log_level"              VARCHAR DEFAULT '',
  "log_level_source"       VARCHAR DEFAULT '',
  "units_images"           UINTEGER DEFAULT 0,
  "units_audio_s_in"       FLOAT DEFAULT 0,
  "units_audio_s_out"      FLOAT DEFAULT 0,
  "units_video_s"          FLOAT DEFAULT 0,
  "units_chars"            UINTEGER DEFAULT 0,
  "units_search"           UINTEGER DEFAULT 0,
  "media_bytes_out"        UBIGINT DEFAULT 0,
  "app"                    VARCHAR DEFAULT '',
  "insured"                UTINYINT DEFAULT 0,
  "provider_cost_micros"   BIGINT DEFAULT 0,
  "error_message"          VARCHAR DEFAULT '',
  "conv_source"            VARCHAR DEFAULT '',
  "cache_savings_micros"   BIGINT DEFAULT 0,
  "span_id"                VARCHAR DEFAULT '',
  "script_version"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "invocation_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000'
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.flag_exposures
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "flag_key"       VARCHAR DEFAULT '',
  "day"            DATE DEFAULT '1970-01-01',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "variant"        VARCHAR DEFAULT '',
  "flag_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "experiment_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "first_ts"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_ts"        TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "exposures"      UBIGINT DEFAULT 0,
  "distinct_id"    VARCHAR DEFAULT '',
  "rule_id"        VARCHAR DEFAULT '',
  "flag_version"   UINTEGER DEFAULT 0,
  "client_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "retention_days" USMALLINT DEFAULT 0,
  "reason"         VARCHAR DEFAULT '',
  "reason_detail"  VARCHAR DEFAULT '',
  "policy_model"   UINTEGER DEFAULT 0,
  PRIMARY KEY ("env_id", "flag_key", "day", "user_id", "variant")
);

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregated warnings; samples hold no identifiers)
CREATE TABLE IF NOT EXISTS {database}.ingest_warnings
(
  "env_id" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"     TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "code"   VARCHAR DEFAULT '',
  "event"  VARCHAR DEFAULT '',
  "count"  UINTEGER DEFAULT 0,
  "sample" VARCHAR DEFAULT '',
  "lib"    VARCHAR DEFAULT ''
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.heatmap_points
(
  "env_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"              TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "uuid"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "session_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "host"            VARCHAR DEFAULT '',
  "pathname"        VARCHAR DEFAULT '',
  "viewport_bucket" USMALLINT DEFAULT 0,
  "type"            ENUM('click', 'rageclick') DEFAULT 'click',
  "x"               USMALLINT DEFAULT 0,
  "y"               UINTEGER DEFAULT 0,
  "retention_days"  USMALLINT DEFAULT 0
);
