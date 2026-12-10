-- Edge headers on request traces (27 §9.2, R-46, #566): the request's edge (edge_kind 'railway' when it came through
-- Railway's edge and the `railway` proxy preset trusted the peer, else ''), the edge's request id (X-Railway-Request-Id,
-- the join key of 27 §10's edge_http_logs), its region (X-Railway-Edge, normalized to the region) and the time it
-- waited between the edge and Ket's root span (Ket's start - X-Request-Start, clamped to 0..15 min, microseconds), and
-- the node that served it (RAILWAY_REPLICA_ID, RAILWAY_REPLICA_REGION, RAILWAY_DEPLOYMENT_ID; '' off Railway). No DSR
-- subject: the table's header is unchanged. Rows stored before this migration have '' and 0.
ALTER TABLE {database}.request_traces {on_cluster}
  ADD COLUMN IF NOT EXISTS edge_kind LowCardinality(String) DEFAULT '',
  ADD COLUMN IF NOT EXISTS edge_request_id String DEFAULT '',
  ADD COLUMN IF NOT EXISTS edge_region LowCardinality(String) DEFAULT '',
  ADD COLUMN IF NOT EXISTS edge_queue_us UInt32 DEFAULT 0,
  ADD COLUMN IF NOT EXISTS replica_id String DEFAULT '',
  ADD COLUMN IF NOT EXISTS replica_region LowCardinality(String) DEFAULT '',
  ADD COLUMN IF NOT EXISTS deployment_id String DEFAULT '';

ALTER TABLE {database}.request_traces {on_cluster}
  ADD INDEX IF NOT EXISTS idx_edge_request edge_request_id TYPE bloom_filter GRANULARITY 4;
