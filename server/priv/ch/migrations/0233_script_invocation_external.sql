-- 12 §5.3, §11 (R-30, #233): invocations of external scripts: the runtime `external` and the workflow tool's own id
-- of the run it started (`external_ref`), '' for every other invocation and for rows stored before this migration.
ALTER TABLE {database}.script_invocations {on_cluster}
  MODIFY COLUMN runtime Enum8('js' = 1, 'elixir' = 2, 'external' = 3);

ALTER TABLE {database}.script_invocations {on_cluster}
  ADD COLUMN IF NOT EXISTS external_ref String DEFAULT '';
