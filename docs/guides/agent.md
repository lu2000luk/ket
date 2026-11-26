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
