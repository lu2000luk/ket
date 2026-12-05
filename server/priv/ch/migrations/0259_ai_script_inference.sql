-- R-29 (04 §16.1): a script's direct model inference names its script version (scv_) and invocation (inv_) on the
-- request row (origin 'script', purpose = the hook id); zero UUIDs for every other request.
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS script_version UUID;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS invocation_id UUID;
