SELECT provider AS g0, plan AS g1, sumIf(reporting_amount_micros, reporting_amount_micros > 0 AND kind NOT IN ('refund_reversal', 'chargeback_reversal')) / 1000000.0 AS v
FROM ket.revenue_events FINAL
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY g0, g1
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

