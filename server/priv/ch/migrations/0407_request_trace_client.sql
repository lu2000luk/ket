-- SDK tracing (21 §6.5, #407): whether a kept request carried the caller's own traceparent, and its sampled flag
-- (13 §16.2 variables trace.client_traced, trace.client_sampled). Rows stored before this migration have 0.
ALTER TABLE {database}.request_traces {on_cluster}
  ADD COLUMN IF NOT EXISTS client_traced UInt8 DEFAULT 0,
  ADD COLUMN IF NOT EXISTS client_sampled UInt8 DEFAULT 0;
