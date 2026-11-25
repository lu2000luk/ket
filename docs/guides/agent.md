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
