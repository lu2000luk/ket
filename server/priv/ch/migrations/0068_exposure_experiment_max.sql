-- 05 §8.3: flag_exposures merges rows by (env_id, flag_key, day, user_id, variant); experiment_id was a plain column,
-- so a merge kept an arbitrary one of the merged rows' ids and an experiment unit could vanish from its analysis
-- (merged with a zero-id exposure through another rule or the default). max keeps the experiment's id (and the
-- later experiment's when two ran on the flag the same day: ids are time ordered).
ALTER TABLE {database}.flag_exposures {on_cluster} MODIFY COLUMN experiment_id SimpleAggregateFunction(max, UUID);
