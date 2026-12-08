-- Request analysis (as built, owner feedback 2026-12-05): who sent a kept request, classified when it is recorded
-- (Ket.Traces.Vars.source/1): dashboard (a member session), ai_proxy (/ai/), custom_route (a script's HTTP route,
-- /c/v1/fn/), scripts (a script actor or an incoming webhook its hooks handle), other. Rows stored before this
-- migration have '' and count as other (Ket.Traces.Read).
ALTER TABLE {database}.request_traces {on_cluster}
  ADD COLUMN IF NOT EXISTS source LowCardinality(String) DEFAULT '';
