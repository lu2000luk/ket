-- Broadcast stats (22 §6, §23.1, R-41, #420): each delivery log row carries the broadcast run (`bcr_`, zero UUID
-- = none) and the recipient's variant, a click row the 1-based index of the tracked link it came through (0 = none
-- or a provider-tracked click) and an open row whether it was a machine open (a privacy proxy or image proxy
-- prefetch, 22 §6.2). No sort-key change; a skip index serves the per-run reads. Rows stored before this migration
-- have empty values.
ALTER TABLE {database}.deliveries {on_cluster}
  ADD COLUMN IF NOT EXISTS run_id UUID,
  ADD COLUMN IF NOT EXISTS variant LowCardinality(String),
  ADD COLUMN IF NOT EXISTS link_index UInt16,
  ADD COLUMN IF NOT EXISTS machine_open Bool;

ALTER TABLE {database}.deliveries {on_cluster} ADD INDEX IF NOT EXISTS idx_run run_id TYPE bloom_filter GRANULARITY 4;
