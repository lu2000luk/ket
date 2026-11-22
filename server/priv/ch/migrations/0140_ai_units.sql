-- 04 §24.1, §17.2 (#140): the model kind and the non-token usage units of an AI request row. 0 when a unit does not
-- apply; seconds are Float32. `model_kind` and `usage_estimated` are also added by #79 (IF NOT EXISTS either way).
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS model_kind LowCardinality(String) DEFAULT 'chat';

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_images UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_audio_s_in Float32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_audio_s_out Float32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_video_s Float32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_chars UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_search UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS media_bytes_out UInt64;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS usage_estimated UInt8;
