SELECT DISTINCT cast(uuid AS STRING) AS id FROM ket.events
WHERE env_id = {env:UUID} AND uuid IN {uuids:Array(UUID)}
  AND ts >= {from:DateTime64(3)} AND ts <= {to:DateTime64(3)}

-- env = "00000000-0000-0000-0000-0000000000e1"
-- from = ~U[2026-12-01 09:55:00.000Z]
-- to = ~U[2026-12-01 10:00:00.000Z]
-- uuids = ["8a000000-0000-8000-8000-000000000001", "8a000000-0000-8000-8000-000000000002"]

