<!-- ket: aliases=guides/agent.md -->
# The Ket agent

Ket's built-in agent answers questions about your product and makes changes for you, using the same operations as
the dashboard and the API. It calls models through Ket's own AI proxy, so it uses the providers you connected in
Settings → AI and its spend shows in AI observability.

## Models: Fast and Smart

Every run uses one of two modes, picked per run (`model_mode: "fast" | "smart"`, Smart by default). Each mode is a
reserved model alias of the project, `ket.agent.smart` and `ket.agent.fast`, plus `ket.agent.small` for background
prose. Until you set them, they use the first connected provider in this order:

| Provider | Smart | Fast |
|---|---|---|
| Anthropic | `claude-opus-5-5` | `claude-sonnet-5-5` |
| OpenAI | `sol-6.2` | `terra-6.1` |
| Gemini | `gemini-4-neon` | `gemini-3.8-flash` |
| OpenRouter | `google/gemini-4-neon` | `openai/terra-6.1` |

Read them with `agent.settings_get` and point a mode at another model with `agent.settings_update`
(`{"fast": {"provider_id": "prv_...", "upstream_model": "..."}}`, `null` goes back to the default). These are
normal alias mappings, so routing, fallbacks and budgets apply.

Every model call of the agent is an AI request row with `origin` `ket_agent` and `purpose` the mode. Filter them in
or out with `ai_requests.list` `origin` (`app` shows only your apps' traffic).

## Runs

```sh
curl -X POST "$KET/api/v1/environments/$ENV/agent/runs" -H "Authorization: Bearer $PAT" \
  -d '{"message": "Which flags changed this week?", "mode": "ask", "model_mode": "fast"}'
```

The call returns at once. Read the run's events with
`GET /api/v1/environments/$ENV/agent/runs/$RUN/events?after_seq=N` until its status is no longer `running`, and
continue the conversation with `POST .../runs/$RUN/messages`. `POST .../runs/$RUN/cancel` stops it.

The agent acts as you: every tool call is an operation checked against your permissions and audited as the agent
on your behalf. The run mode decides what changes do:

- `ask`: no changes (the only mode without `agent:write`).
- `propose` (default): every change waits for you; the run shows `awaiting_approval`. Replying instead of approving
  leaves the change unapplied.
- `auto`: plain writes run in non-production environments; destructive, external and production changes still wait.
- `dry_run`: changes are simulated where the operation supports it.

A run stops at 40 model turns, 200 tool calls, 30 minutes of work or its budget (default $2, `budget_micros` up to
$20). Each member can have two runs working at once.

## Writing scripts

Ask the agent for a script ("count each user's signups", "tag crashes from the payments module") and it follows
the authoring loop:

1. `scripts_hooks_catalog` to pick the hook. A script that only records or notifies registers the `.background`
   id so it never delays the call.
2. `scripts_typecheck` on the files until they type-check (npm packages are imported by name and pinned to an
   exact version through esm.sh).
3. `script_versions_create` and `script_versions_get` to build a version, which runs nowhere until deployed.
4. `scripts_test_cases` on the version against sampled real events (or captured invocations, or hand-written
   ctx): writes are captured, never applied, and the result lists what the script would have written.
5. `scripts_deploy` to a non-production environment first, as a canary when a stable version is live, then
   `scripts_canary_status` and `scripts_promote` or `scripts_rollback`.

The agent cannot skip steps: uploading files it has not type-checked, deploying a version it has not tested in the
same run with at least one passing case and no errors, or deploying to production before a non-production
environment, answers `precondition_failed`. The agent never grants a script new capabilities: the first deploy of a
script that asks for them (or a version that asks for more) is yours to make.

## Ask a question, explain a chart

`insights.ask` (`POST /api/v1/environments/$ENV/insights/ask`, `{"question": "Daily signups last 2 weeks"}`) is the
fast path behind the Insights Ask box: one Fast model call turns the question into an insight query, names are
checked against your event and property catalog (a close typo such as `sign_up` → `signup` is fixed and listed in
`substitutions`; otherwise the model gets one retry with the errors), and the query runs like `insights.query`.
The returned `spec` is the query builder's state; save it with `insights.create`. A question one insight query
cannot answer (low confidence, ambiguous, or still invalid) starts a Smart agent run seeded with the attempt
(`status: "escalated"`, `run_id`); pass `"escalate": false` to get the attempt back instead. `"run": false` skips
running the query.

The escalated run writes read-only KetQL (`sql_query`) and, when the result needs reshaping, drafts an
`insights.transform(name).run` transform and tests it against the result (`insights.transforms.test`). Its answer
shows the SQL and the transform code, and its charts, tables and stats are blocks that read their values from the
run's stored results (`agent.results_get`, `GET .../agent/runs/$RUN/results/res_1`), never from numbers the model
wrote: a stat whose value is not in its result is refused. With `agent:write` the run is in propose mode, so "Save
as insight", "Add to dashboard", "Schedule report" and deploying the transform are proposals you approve; without
it the run is read only.

`insights.summarize` (`POST .../insights/summarize`) explains a chart in at most 80 words with `ket.agent.small`.
Give `insight_id`, an insight `query`, or the `result` the page already shows. Every number in the text must come
from the chart's fact sheet (returned as `facts`); otherwise it is rewritten once, then replaced by a plain summary
of the facts (`fallback: true`). Explanations are cached per insight and result; `"refresh": true` skips the cache.

Both calls are AI requests with origin `ket_agent` and need `insights:read`; escalation also needs `agent:read`.

## Evals

The NL → insight and explain-this-chart eval cases are `bench/agent-evals/cases/insights/*.json`, each with its
recorded model answers in `bench/agent-evals/cassettes/<id>.json`. They replay through the AI proxy against
`bench/mock-provider` at no model cost: `MIX_ENV=test mix test test/agent_eval`. The prompt → insight cases with SQL and
transforms are `bench/agent-evals/cases/insights_sql/*.json`: the escalated run's turns come from the same cassette
and its ClickHouse reads from the case's `tool_replay`.

## In the scratchpad and the script editor

Both pages have an **Agent** tab next to their output (⌘J opens it there). It works on what you see: every message
carries the scratch or the editor's files, unsaved edits included.

- **Scratchpad**: describe what the scratch should do. The agent writes it into your editor, runs it as you, reads
  the console and fixes it until it does what you asked (each version it runs replaces the editor text; *Restore
  yours* brings back what you had). Runs are read-only. With *Allow writes* on, the agent may ask to run with
  writes: that run is an approval card first, and in production approving it is the confirmation.
- **Script editor**: the agent type-checks a change and proposes it as a version. The card shows the diff against
  your editor; *Accept into editor* puts the files in your buffer (Save commits them, Deploy ships them) and keeps
  the version for tests, which the agent runs on real events before it may propose a deploy.

## The docs it reads

The agent answers questions about Ket from these docs, through its docs tools (`docs_search`, `docs_read`,
`docs_script_api`). By default it reads the copy bundled with the server, offline. [Docs settings](docs-settings.md)
points it at a docs MCP server or refreshes the local copy.
