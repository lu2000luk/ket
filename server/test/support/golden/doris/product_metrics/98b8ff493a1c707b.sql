SELECT reporting_currency AS g0, -coalesce(sum(CASE WHEN kind = 'refund' THEN reporting_amount_micros END), 0) / 1000000.0 AS v
FROM ket.revenue_events
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

