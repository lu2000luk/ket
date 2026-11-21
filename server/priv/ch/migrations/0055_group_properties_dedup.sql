-- 02 §6.6: group_properties gets its batcher (#38), so it needs the dedup window every batcher table sets; a
-- replayed range with the same insert_deduplication_token is then dropped. 0003 created it without one.
ALTER TABLE {database}.group_properties {on_cluster} MODIFY SETTING non_replicated_deduplication_window = 1000;
