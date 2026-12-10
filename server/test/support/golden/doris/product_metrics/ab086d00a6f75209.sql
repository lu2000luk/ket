SELECT provider AS g0, plan AS g1, coalesce(sum(CASE WHEN reporting_amount_micros > 0 AND kind NOT IN ('refund_reversal', 'chargeback_reversal') THEN reporting_amount_micros END), 0) / 1000000.0 AS v
FROM ket.revenue_events
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0, g1
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

