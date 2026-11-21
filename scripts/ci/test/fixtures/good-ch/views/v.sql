-- a comment
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.v DEFINER = d SQL SECURITY DEFINER AS
  SELECT e.id FROM {database}.a AS e LEFT JOIN (SELECT id FROM ket.b WHERE env_id = toUUID('{env_id}')) AS o ON o.id = e.id
  WHERE e.env_id = toUUID('{env_id}');
