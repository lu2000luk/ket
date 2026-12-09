SELECT DISTINCT toJSONString(labels)
FROM ket.krm_series
WHERE env_id IN ({e0:UUID}) AND metric = {metric:String}
LIMIT 5000

-- e0 = "00000000-0000-0000-0000-000000000001"
-- metric = "system.cpu.utilization"

