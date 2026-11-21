-- 02 §6.6: every Ket table sets a dedup window, so a batcher range re-inserted with its insert_deduplication_token
-- (a crash between insert and checkpoint) is dropped instead of double counting flag_exposures.exposures or
-- duplicating heatmap points. 0005 created both without one.
ALTER TABLE {database}.flag_exposures {on_cluster} MODIFY SETTING non_replicated_deduplication_window = 1000;

ALTER TABLE {database}.heatmap_points {on_cluster} MODIFY SETTING non_replicated_deduplication_window = 1000;
