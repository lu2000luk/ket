-- 04 §17.2 (as built): the provider's own error message of a failed request (scrubbed of secrets), next to error_code.
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS error_message String;
