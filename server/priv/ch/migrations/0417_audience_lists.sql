-- Audience list members (22 §4.2, §23.1, R-41, #417): one immutable snapshot per list import (`import_id`); the
-- list (`audience_lists`, app DB) points at its current import and older imports are deleted after 7 days
-- (Ket.Messaging.AudienceLists.prune/1). Ids are the 16 bytes of the Ket ids (`aul_`, `usr_`). `id_hash` is the
-- lowercase hex sha256 of the normalized identifier (as built: hex text instead of FixedString(32) bytes, so the
-- three backends store the same value), never the identifier. `attrs` are the list's extra columns, the
-- `list.<column>` template variables. Broadcast audiences read members through `ket_canon(user_id)`, so a later
-- identity merge is followed.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.audience_list_members {on_cluster}
(
  env_id UUID, list_id UUID, import_id UUID, user_id UUID, id_hash String,
  attrs Map(String, String), added_at DateTime64(3, 'UTC')
)
ENGINE = {engine}ReplacingMergeTree
ORDER BY (env_id, list_id, import_id, user_id);
