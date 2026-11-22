-- 05 §2.4, §8.6.3: the evaluation reason of an exposure and its Ket detail (OVERRIDE, TARGET, POLICY_HOLDOUT, ...),
-- so policy delta fits can tell randomized assignments (SPLIT through an explore arm or an experiment) from
-- non-random switches and drop policy-served units. Rows stored before this migration have empty values.
ALTER TABLE {database}.flag_exposures {on_cluster}
  ADD COLUMN IF NOT EXISTS reason SimpleAggregateFunction(any, LowCardinality(String)),
  ADD COLUMN IF NOT EXISTS reason_detail SimpleAggregateFunction(any, LowCardinality(String));
