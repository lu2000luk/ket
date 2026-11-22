-- 04 §17.2, §25.7 (#169): realtime sessions record audio seconds next to tokens; model_kind (0079) says `realtime`.
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_audio_s_in Float32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS units_audio_s_out Float32;
