-- Retention TTLs saturate instead of wrapping (verification of Milestone E). `Date`/`DateTime` + days wraps past
-- 2149-06-06 / 2106-02-07 to 1970, so a row with a clamped far-future client clock (Ket.Ingest.Rows clamps to
-- 2299 / 2149-06-06) or a large retention_days expired at once and was dropped by the next TTL merge. Each TTL now
-- adds in DateTime64 / Date32 and caps at the narrow type's max (2106-02-07 / 2149-06-06), where such rows expire.

ALTER TABLE {database}.events {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.user_event_counts {on_cluster}
  MODIFY TTL toDate(least(toDate32(day) + toIntervalDay(retention_days), toDate32(65535)));

ALTER TABLE {database}.crash_occurrences {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.feedback {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.ai_requests {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.heatmap_points {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.ai_bodies {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(body_retention_days + if(request_ref != '' OR response_ref != '', 3, 0)), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.ai_satisfaction_estimates {on_cluster}
  MODIFY TTL toDateTime(least(msg_ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.release_sessions {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.release_health_daily {on_cluster}
  MODIFY TTL toDate(least(toDate32(day) + toIntervalDay(retention_days), toDate32(65535)));

ALTER TABLE {database}.consent_records {on_cluster}
  MODIFY TTL toDateTime(least(received_at + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.object_refs {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days + 7), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.sessions {on_cluster}
  MODIFY TTL toDateTime(least(end_ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));

ALTER TABLE {database}.flag_exposures {on_cluster}
  MODIFY TTL toDate(least(toDate32(day) + toIntervalDay(retention_days), toDate32(65535)));

ALTER TABLE {database}.feedback_texts {on_cluster}
  MODIFY TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));
