SELECT to_json(labels), cast(monitor_id AS STRING)
FROM ket.krm_series
WHERE env_id = {env:UUID} AND metric = {metric:String}
LIMIT 20000

-- env = "00000000-0000-0000-0000-000000000001"
-- metric = "jvm.memory.used"

