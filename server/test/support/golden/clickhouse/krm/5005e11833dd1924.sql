SELECT toJSONString(labels), toString(monitor_id)
FROM ket.krm_series FINAL
WHERE env_id = {env:UUID} AND metric = {metric:String}
LIMIT 20000

-- env = "00000000-0000-0000-0000-000000000001"
-- metric = "jvm.memory.used"

