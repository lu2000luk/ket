# AI gateway

Ket's AI proxy sits between your app and every model provider. Your code keeps using the OpenAI, Anthropic or
Gemini SDK it already has; only the base URL, the key and the model name change. Ket then routes, retries, caches,
limits, logs and prices every request.

```sh
curl https://ket.example.com/ai/v1/chat/completions \
  -H "Authorization: Bearer ket_sk_…" -H "Content-Type: application/json" \
  -H "ket-user-id: u_42" -H "ket-conversation-id: support-8812" \
  -d '{"model": "smart", "messages": [{"role": "user", "content": "Summarize my last order"}]}'
```

```python
from openai import OpenAI

client = OpenAI(base_url="https://ket.example.com/ai/v1", api_key="ket_sk_…")
reply = client.chat.completions.create(model="smart", messages=[{"role": "user", "content": "Hi"}])
```

`smart` is a model **alias**: a name you define in Ket and map to real models per environment.

## Endpoints

| Format | Routes under `/ai/v1` |
|---|---|
| OpenAI | `chat/completions`, `responses`, `embeddings`, `images/generations`, `images/edits`, `images/variations`, `audio/speech`, `audio/transcriptions`, `audio/translations`, `videos`, `files`, `batches`, `models`, `realtime` (WebSocket) |
| Anthropic | `messages`, `messages/count_tokens` |
| Gemini | `/ai/v1beta/models/{model}:generateContent`, `:streamGenerateContent`, `:countTokens`; Gemini Live over WebSocket |
| Others | `rerank`, `decisions` (OpenRouter), `models/{model}/endpoints` and `generation?id=` (OpenRouter's shapes), `prompts/{slug}` |

A request in one format can be served by a provider of another: Ket translates the body and the answer, and says
what it changed in `x-ket-dropped-params`, `x-ket-clamped-params` and `ket-warning`.

Keys go in `Authorization: Bearer`, `x-api-key` (Anthropic SDKs) or `x-goog-api-key` / `?key=` (Google SDKs).
Secret keys (`ket_sk_`) and virtual keys (`ket_vk_`) work; public keys do not.

## Set it up

1. **Add a provider** (**AI → Providers**, [`ai_providers.create`](../reference/api/ai/ai_providers.create.md)):
   OpenRouter, Anthropic, Google, any OpenAI-compatible server (OpenAI, a local vLLM or Ollama, …) or a custom one
   through a conversion script. Its API key is stored encrypted and never shown again. An org-level provider is
   shared by every project; a project can add its own or override one.
2. **Create an alias** (**AI → Models**, [`ai_aliases.create`](../reference/api/ai/ai_aliases.create.md)): `smart`,
   `fast`, `embed`. It serves one kind (`chat`, `embedding`, `rerank`, `image`, `video`, `tts`, `stt`,
   `decision`), can require capabilities (tools, vision, …) and can fill default parameters.
3. **Map it per environment** ([`ai_aliases.set_targets`](../reference/api/ai/ai_aliases.set_targets.md)): one or
   more targets (a provider and its model name) with weights and priorities.
4. **Call it** with the alias as `model`.

```json
{
  "targets": [
    {"provider_id": "prv_…anthropic", "upstream_model": "claude-sonnet-4-5", "priority": 0, "weight": 1000},
    {"provider_id": "prv_…openrouter", "upstream_model": "openai/gpt-5", "priority": 1, "weight": 1000}
  ],
  "strategy": "priority_weighted",
  "total_timeout_ms": 60000
}
```

Priority 0 is the first tier; later tiers are fallbacks. Within a tier, weights split traffic. Other strategies:
`lowest_cost`, `lowest_latency`, `balanced`. Models with *direct access* on can also be called by
`<provider slug>/<model>` without an alias.

## What happens to a request

1. **Authenticate** the key; a virtual key must come from one of its allowed origins.
2. **Route**: the alias, then routing rules, then the `ai.onRequest.initialPickModel` script hook if you wrote one.
3. **Check**: rate limits, budgets and pre guardrails.
4. **Cache**: a response cache hit answers at once with zero usage.
5. **Call** the first healthy target. Before the first byte, a failure (5xx, timeout, 429, a context-length error)
   falls back to the next target. A provider rejecting the key answers `502 provider_auth_failed`.
6. **Answer** in the client's format, with post guardrails applied, and log the request with its usage and cost.

Response headers tell you what happened: `ket-request-id` (`air_…`), `ket-model` (the alias), `ket-provider`,
`ket-upstream-model`, `ket-attempts`, `ket-route-reason` (`alias`, `rule:<id>`, `hook`, `fallback`, …), `ket-cache`
(`hit`, `miss`, `bypass`) and `ket-cost-micros` on non-streamed answers.

## Request headers

| Header | Does |
|---|---|
| `ket-user-id` | your app's user id: per-user spend, limits, budgets, satisfaction |
| `ket-user-token` | proves the user (required for virtual keys used from browsers) |
| `ket-conversation-id` | groups requests into a conversation; also keeps a conversation on one target so prompt caches stay warm |
| `ket-properties` | a JSON object (≤ 4 KB) stored with the request and readable by routing rules |
| `ket-log` | `none`, `metadata` or `full` for this request (virtual keys may only lower it) |
| `ket-cache` | `on`, `on;ttl=600`, `off` or `refresh` |

## Control

| Tool | Does | Op |
|---|---|---|
| Routing rules | KEX conditions over the request, the user, the key and spending: route to another alias, set parameters or deny | [`ai_routing_rules.create`](../reference/api/ai/ai_routing_rules.create.md) |
| Rate limits | requests, tokens per minute or concurrency per environment, key or user | [`ai_rate_limits.create`](../reference/api/ai/ai_rate_limits.create.md) |
| Budgets | cost or tokens per period per environment, key, user, alias or cohort: block (`402 budget_exceeded`), notify or downgrade to a cheaper model | [`ai_budgets.create`](../reference/api/ai/ai_budgets.create.md) |
| Guardrails | PII and regex redaction, token and cost caps, JSON schema checks, moderation and prompt-injection heuristics; block, redact, flag or reroute | [`ai_guardrails.create`](../reference/api/ai/ai_guardrails.create.md) |
| Response cache | exact (and, per alias, semantic) caching of answers | `response_cache` on [`ai_aliases.set_targets`](../reference/api/ai/ai_aliases.set_targets.md) |
| Virtual keys | `ket_vk_` keys limited to some aliases, origins, a budget and rate limits; safe in a browser with user tokens | [`ai_virtual_keys.create`](../reference/api/ai/ai_virtual_keys.create.md) |

A routing rule:

```json
{"name": "long prompts to the big model", "when": "request.est_input_tokens > 50000", "then": {"route": "smart"}}
```

The `when` language is [KEX](../reference/kex.md).

## Prompts and presets

Store prompts in Ket, version them and point labels (`production`, `staging`) at versions
([`ai_prompts.create`](../reference/api/ai/ai_prompts.create.md)). Call a managed prompt as the model
`ket/prompt:<slug>@<label>` with `ket_prompt_variables` in the body; Ket renders it and routes to its model. Apps
read a prompt with `GET /ai/v1/prompts/<slug>?label=production` (cached with `ETag`). Changing the label ships a new
prompt without a deploy.

## Seeing what happened

| Page | Shows | Op |
|---|---|---|
| **AI → Requests** | every logged request: model, provider, status, tokens, cost, latency; bodies at log level `full` | [`ai_requests.list`](../reference/api/ai/ai_requests.list.md) |
| **AI → Spend** | cost and tokens per period by key, user, alias, model, provider or app | [`ai_spend.query`](../reference/api/ai/ai_spend.query.md) |
| **AI → Conversations** | requests grouped by conversation | [`ai_conversations.list`](../reference/api/ai/ai_conversations.list.md) |
| **AI → Status** | provider health and recent errors | [`ai_status.get`](../reference/api/ai/ai_status.get.md) |
| **AI → Playground** | try a model or alias, compare answers | [`ai_playground.run`](../reference/api/ai/ai_playground.run.md) |
| **AI → Evals** | datasets, evaluators and eval runs | [`ai_eval_runs.create`](../reference/api/ai/ai_eval_runs.create.md) |

The log level is set per environment ([`ai_settings.update`](../reference/api/ai/ai_settings.update.md)): `none`
(counters only), `metadata` (a row per request, the default) or `full` (rows plus redacted bodies, kept
`body_retention_days`). Reading bodies needs `ai:debug`. An end user's opt-out caps their requests at `metadata`.

[AI satisfaction](ai-satisfaction.md) estimates, per answer, whether the user was happy with it.

## From scripts

Scripts call models through the same proxy with `ai.complete({model, messages})` (logged and counted like any
request), and AI hooks run inside the proxy: `ai.onRequest.initialPickModel` picks the model per request,
`ai.onRequest.beforeSend` and `ai.onResponse` see the request and the answer, `ai.conversation.newMessage` sees each
message and `ai.budgetExceeded` reacts to a used-up budget. See the [script API](../reference/scripts/ai.md).

## Troubleshooting

| Error | Cause |
|---|---|
| `404 unknown_model` | The alias is not mapped in this environment, or the `<provider>/<model>` name has no direct access. `GET /ai/v1/models` lists what the key may call. |
| `403 model_not_allowed` | A virtual key's `allowed_aliases`, or a routing rule's `deny`. |
| `403 forbidden` | A public key, or a virtual key called from an origin it does not allow. |
| `402 budget_exceeded` | A budget with `action: block` is used up for this period: [`ai_budgets.status`](../reference/api/ai/ai_budgets.status.md). |
| `429 rate_limited` | An AI rate limit; wait `retry-after`. |
| `400 guardrail_blocked` | A guardrail with `action: block` matched. The request row is flagged with which one. |
| `502 provider_auth_failed` | The provider rejected the stored key. Rotate it on the provider page; Ket stops using that provider for 5 minutes. |
| `503 no_healthy_target` | Every target is failing or cooling down: check **AI → Status**. |
| `504 upstream_timeout` | The provider did not answer within the alias's timeouts. |
