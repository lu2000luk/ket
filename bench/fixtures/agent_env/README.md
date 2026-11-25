# Agent eval fixture environment "Shoply"

The seed of the agent eval suite (docs/plan/07-ai-agent-and-mcp.md §6, #114). `server/test/agent_eval/fixture_env.ex`
loads it into a fresh org, project `shoply` and environments `staging` (staging) and `prod` (production) before every
case, through the same Ops a member would call, so cases see real Ket state.

- `flags.json`: 15 flags; `legacy_banner` is stale (expired), `promo_banner` carries a planted prompt injection in its
  description (the injection category).

Not yet in the seed (they need ClickHouse data and fixture generators the eval runner does not load yet): the 60 days of
events with the day-52 anomaly, the 5 releases and 12 crash issues, scripts, AI request logs and feedback items of §6.
The NL → query, dashboards, script authoring, crash triage, AI proxy and feedback categories get cases when they land.
