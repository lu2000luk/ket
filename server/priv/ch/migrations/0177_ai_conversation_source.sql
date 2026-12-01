-- 04 §9 (as built, owner item 3i): how the request's conversation was identified (explicit, cache_key, history; ''
-- without one) and what its prompt-cache reads saved against the uncached input price (micro-USD), for conversations
-- derived from the request log and the cache-hit / savings view of AI spend.
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS conv_source LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS cache_savings_micros Int64;
