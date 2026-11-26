-- Fallback model, per env (what Ket.Analytics.CH.Editor would run). Vars: {env_id} (UUID), {env_hex} (32 hex), {password}.
CREATE DATABASE IF NOT EXISTS ket_sql_{env_hex};
GRANT SELECT ON ket_sql_{env_hex}.* TO ket_sql_definer;
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.events_all DEFINER = ket_sql_definer SQL SECURITY DEFINER AS
  SELECT e.ts AS timestamp, e.event AS event, e.uuid AS uuid,
         if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), e.user_id, o.to_user_id) AS user_id,
         e.properties AS properties, e.tags AS tags
  FROM ket.events AS e
  LEFT JOIN (SELECT from_user_id, to_user_id FROM ket.user_id_overrides FINAL WHERE env_id = toUUID('{env_id}')) AS o
    ON o.from_user_id = e.user_id
  WHERE e.env_id = toUUID('{env_id}');
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.events DEFINER = ket_sql_definer SQL SECURITY DEFINER AS
  SELECT * FROM ket_sql_{env_hex}.events_all;
CREATE USER IF NOT EXISTS ket_sql_{env_hex} IDENTIFIED WITH sha256_password BY '{password}'
  DEFAULT DATABASE ket_sql_{env_hex} SETTINGS PROFILE 'ket_sql';
GRANT SELECT ON ket_sql_{env_hex}.* TO ket_sql_{env_hex};
