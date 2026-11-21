CREATE VIEW ket_sql_{env_hex}.v DEFINER = d SQL SECURITY DEFINER AS
  SELECT e.id FROM ket.a AS e LEFT JOIN (SELECT id FROM ket.b WHERE env_id = toUUID('{env_id}')) AS o ON o.id = e.id;
