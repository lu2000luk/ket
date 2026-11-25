-- 03 §6.4 (R-27): the hook output cache outcome of an invocation of a handler with `deps` ('hit', 'miss',
-- 'bypass'), '' for every other invocation and for rows stored before this migration.
ALTER TABLE {database}.script_invocations {on_cluster}
  ADD COLUMN IF NOT EXISTS cache LowCardinality(String) DEFAULT '';
