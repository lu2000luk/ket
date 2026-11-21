# 04 — AI proxy / gateway

Status: draft v2 · 2026-11-20 (owner answers of 10 Part 2 applied) · owner of this file: principal engineer (AI)
Scope: everything under `Ket.AI.*` and `/ai/*`. That covers the ingress APIs, provider adapters, format translation, the model registry and aliases, smart routing, prompt-caching parity with OpenRouter, response and semantic caches, conversations, spend, budgets and rate limits, provider credentials, prompt logging with redaction, satisfaction estimation, guardrails, prompts, the playground and evals.
Not in scope (interfaces only, §22): the script runtime and the final `.d.ts` (scripting plan), the ingest WAL and batchers (ingest plan), the KEX expression language (flags plan), Feedback storage (feedback plan), dashboard UI layout (UI plan), MCP transport (agent/MCP plan).

Follows `01-architecture.md` (§15 naming, §16 glossary, §11 budgets) and the owner rulings in `10-decisions.md` Part 2. Ket is self-hosted only (R-1): every provider connection, alias and script is configured by a trusted admin of the one install, so nothing here isolates admins from each other. End users of the customer's app stay untrusted: `vk` keys, user tokens, rate limits, budgets, request validation and the SSRF guard on fetched URLs exist for them. Facts that must be re-checked before code depends on them are marked **[verify]**. Features that go beyond the owner's spec are marked **[added]**. Tiers are v1 / later (R-2).

---

## 0. Decisions at a glance

| # | Decision | Choice |
|---|---|---|
| A1 | Ingress shapes | Native-compatible endpoints for **OpenAI Chat Completions**, **Anthropic Messages**, **Gemini generateContent** and **OpenAI Responses**, all v1. Official SDKs work with only a base-URL change. |
| A2 | Hot path | Plain `Plug.Router` (`KetWeb.AI.Router`) on the AI listener (8080). The public hostname is shared with ingest and routed by path (OD-86, §2.1); long streams and ingest never share a listener. No Phoenix pipeline. Auth, budgets, routing, health and aliases are all read from ETS. No app-DB or ClickHouse call on the request path. |
| A3 | Same-format traffic | **Passthrough**: request bytes are forwarded with only top-level fields patched, and response bytes are relayed verbatim. Usage is extracted by scanning, not by parsing every chunk. |
| A4 | Cross-format traffic | Translated through a canonical IR (`Ket.AI.IR`). The capability matrix is code (`Ket.AI.Translate.capabilities/0`) and the docs table is generated from it. Lossy cases return `400 unsupported_feature`; nothing is silently dropped, with one exception: sampling params the target does not support (OpenRouter `require_parameters` semantics, §5.4). Lenient translation is the default only for `ket.auto` (OD-64). |
| A5 | Upstream HTTP | Finch. **HTTP/1.1 pools for streaming** (pull-based reads give real TCP backpressure). HTTP/2 only for non-streaming, because Finch HTTP/2 streaming has no backpressure ([Finch docs](https://finch.hexdocs.pm/Finch.html)). |
| A6 | Streaming relay | The relay runs in the Bandit request process: `Finch.stream_while/5`, or `Mint.HTTP1` passive mode if spike S-AI-2 shows keepalive pings need it (§3.3). Each upstream chunk goes to `Plug.Conn.chunk/2` as the same binary (no copy, no re-encode). If the client disconnects, the abort behavior decides (OD-61, §3.6): `cancel` (default) halts and closes the upstream connection; `drain` reads the upstream to the end for exact usage and a complete log. |
| A7 | Caching parity | We mirror OpenRouter's documented behavior: `cache_control` passthrough and translation, top-level automatic caching, `prompt_cache_key` / `prompt_cache_options` / `prompt_cache_breakpoint`, the same **sticky-routing key definition and activation rules**, and the same `usage` fields (`prompt_tokens_details.cached_tokens`, `cache_write_tokens`, `cost`, `cost_details`). Sticky placement is implemented statelessly with weighted rendezvous hashing (§8.4). |
| A8 | Cache key rule (owner) | Every cache key (provider prompt cache affinity, response cache, semantic cache) includes `provider_connection + upstream_model`. Any change of model or provider is treated as a cache reset and reported (`cache_reset_reason`). |
| A9 | Routing pipeline | requested model → alias resolution → env routing rules → conversation override → `ai.onRequest.initialPickModel` sync hook (optional `utils.smartDecide`) → target selection (capability filter → health → sticky → weighted score) → attempt loop with pre-first-byte fallback. |
| A10 | Conversation state | Owner-routed through `Ket.Shard` (hot), persisted in batches to app-DB `ai_conversations`. Hook effects (`setModel`, `setModelReasoningEffort`) are durable conversation overrides. `ai.conversation.newMessage` is sync (awaited before routing); `ai.conversation.newMessage.background` is the async variant (R-5, OD-05). |
| A11 | Spend and limits | Per-node ETS counters, gossiped every 1 s and reconciled from the ClickHouse `ai_spend_daily` view. The default limit is soft (overshoot bounded by 1 s of spend). Per-key strict reservation mode is available. Scripts read `ctx.spending` (environment) and `ctx.user.spending` (that user) (OD-04). |
| A12 | Logs | One row per request in CH `ai_requests` (through the shared WAL and batcher). Bodies go to `ai_bodies` (≤ 64 KB per side inline, larger in object storage) after redaction. Raw SSE is stored compressed and reconstructed when someone views it. Level: admin-set env default (`metadata` out of the box), overridable per request by scripts (`ctx.logMode("full")`) or by `sk` callers (`ket-log`) (OD-55). |
| A13 | Satisfaction | All v1 (OD-12). SDK interaction signals are ordinary `$ai_interaction` events. Server-side features include follow-up similarity and finish reason. Scoring goes heuristic v0, then a per-project logistic model (Scholar), with an opt-in sampled LLM judge. Estimates are evaluated against explicit thumbs and ratings and are readable with a secret key only (OD-60). |
| A14 | App API parity | Every AI capability that scripts or the dashboard use is also an Op in the registry and so a secret-key REST endpoint (R-3, ADR-31). The list is in §18.1; nothing in this plan is script-only or dashboard-only. |

Decided
- Ingress placement (OD-86): one public hostname for ingest and the AI proxy, routed by path. The reverse proxy in front of Ket sends `/ai/*` to the AI listener (8080) and the edge paths (`/i/`, `/f/`, `/c/`) to the edge listener (8081). `vk` browser traffic therefore uses the same hostname as the SDKs; CORS for `vk` origins stays (§10.4) because the customer's app origin differs from Ket's.

Risks
- A4's "no silent drop" will surprise users who come from gateways that drop silently. Mitigation: `ket-translation: lenient` request header opts into dropping with `ket-warning` response headers.

---

## 1. Feature inventory and tiers

Owner-listed items are unmarked. Everything else is **[added]**.

| Area | Feature | Tier | Module | Reference |
|---|---|---|---|---|
| Ingress | OpenAI Chat Completions `/ai/v1/chat/completions` (stream + non-stream) | v1 | `KetWeb.AI.OpenAIChat` | OpenRouter, Portkey |
| | Anthropic Messages `/ai/v1/messages` + `count_tokens` | v1 | `KetWeb.AI.AnthropicMessages` | — |
| | Gemini `/ai/v1beta/models/{m}:generateContent` / `:streamGenerateContent?alt=sse` | v1 | `KetWeb.AI.Gemini` | — |
| | OpenAI Responses `/ai/v1/responses` (stateless subset; no `store`) **[added]** | v1 | `KetWeb.AI.OpenAIResponses` | OpenRouter |
| | `/ai/v1/models` (lists aliases + models with direct access on) **[added]** | v1 | `KetWeb.AI.Models` | OpenAI-compatible tools |
| | Embeddings `/ai/v1/embeddings` **[added]** | v1 | `KetWeb.AI.Embeddings` | Portkey, LiteLLM |
| | Gemini Interactions API ingress **[added]** | later | — | [Gemini Interactions](https://aistudio.google.com/docs/thinking) |
| | Batch API passthrough, image/audio generation **[added]** | later | — | OpenRouter |
| | OpenRouter drop-in request extensions: `session_id`, `models[]` fallbacks, `reasoning{}` | v1 | `Ket.AI.Formats.OpenAIChat` | OpenRouter |
| | OpenRouter `provider{}` object (order, only, ignore, allow_fallbacks, sort, max_price, zdr, data_collection, require_parameters) **[added]** | v1 | `Ket.AI.Router` | [OpenRouter provider routing](https://openrouter.ai/docs/guides/routing/provider-selection) |
| Targets | OpenRouter, Anthropic, Gemini (AI Studio), any OpenAI-compatible endpoint (vLLM, Ollama, Together, Groq, DeepSeek, xAI, …) | v1 | `Ket.AI.Providers.*` | — |
| | OpenAI first-party (an OpenAI-compatible preset with Responses support) **[added]** | v1 | `Ket.AI.Providers.OpenAICompat` | — |
| | AWS Bedrock (Mantle endpoint: Anthropic Messages + OpenAI chat) **[added]** — Mantle first (OD-62) | v1 | `Ket.AI.Providers.Bedrock` | [AWS Mantle Messages](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-messages-api.html) |
| | AWS Bedrock Converse (`bedrock-runtime`) for models not on Mantle **[added]** (OD-62) | later | `Ket.AI.Providers.Bedrock` | — |
| | Google Vertex AI (Gemini native, Claude rawPredict) **[added]** | v1 | `Ket.AI.Providers.Vertex` | — |
| | Azure OpenAI / Foundry **[added]** | v1 | `Ket.AI.Providers.Azure` | — |
| Streaming | SSE passthrough, backpressure, client-abort handling (`cancel` default \| `drain`, per model and per request, OD-61) | v1 | `Ket.AI.Relay` | — |
| | Mid-stream error events in the ingress format, partial-usage estimation **[added]** | v1 | `Ket.AI.Relay` | — |
| Translation | OA-chat ↔ Anthropic ↔ Gemini: text, images, PDFs, tools, tool results, structured output, reasoning, cache markers, usage, stop reasons | v1 | `Ket.AI.Translate` | OpenRouter |
| | Responses ↔ others | v1 | `Ket.AI.Translate` | — |
| Registry | Model aliases with usage description (for `forDeciding()`) | v1 | `Ket.AI.Registry` | — |
| | Model catalog with pricing/capabilities, shipped + daily sync from OpenRouter `/api/v1/models` **[added]** | v1 | `Ket.AI.Catalog` | OpenRouter, LiteLLM |
| | Per-env alias → targets mapping with weights/priority | v1 | `Ket.AI.Registry` | Portkey |
| | Per-model direct access toggle (`provider/model` without an alias, OD-57) | v1 | `Ket.AI.Registry` | OpenRouter |
| Routing | Rule-based routing (expression on request/user/cohort/flag) | v1 | `Ket.AI.Router.Rules` | Portkey conditional |
| | Hook `ai.onRequest.initialPickModel` | v1 | `Ket.AI.Hooks` | — |
| | `utils.smartDecide` with decision model | v1 | `Ket.AI.Decide` | OpenRouter auto |
| | Built-in alias `ket.auto` (smartDecide over all aliases with usage descriptions, no script) **[added]** | v1 | `Ket.AI.Decide` | OpenRouter Auto Router |
| | Fallbacks, retries, timeouts | v1 | `Ket.AI.Router` | Portkey |
| | Weighted load balancing, health/circuit breakers | v1 | `Ket.AI.Router.Health` | OpenRouter |
| | Latency/cost-aware scoring (EWMA TTFT, tok/s, effective price incl. cache) | v1 | `Ket.AI.Router.Score` | OpenRouter |
| | Context-length fallback (route to a larger-context target on overflow) **[added]** | v1 | `Ket.AI.Router` | — |
| | Hook simulation: replay logged requests through a script version, diff routing + cost **[added]** | v1 | `Ket.AI.Simulate` | — |
| Caching | Provider prompt-cache passthrough (`cache_control`, top-level auto) | v1 | `Ket.AI.PromptCache` | [OpenRouter caching](https://openrouter.ai/docs/guides/best-practices/prompt-caching) |
| | Cache marker translation across formats | v1 | `Ket.AI.PromptCache` | OpenRouter |
| | Sticky provider routing (OpenRouter key semantics) | v1 | `Ket.AI.Router.Sticky` | OpenRouter |
| | Cache usage + cost + savings reporting | v1 | `Ket.AI.Observe` | OpenRouter |
| | Gemini explicit cache (`cachedContents`) from `cache_control` | v1 | `Ket.AI.Providers.Gemini.CacheManager` | OpenRouter |
| | Auto `prompt_cache_key` for OpenAI targets **[added]** | v1 | `Ket.AI.PromptCache` | — |
| | Exact-match response cache **[added]** | v1 | `Ket.AI.Cache` | Helicone |
| | Semantic cache **[added]** | later | `Ket.AI.Cache.Semantic` | Portkey |
| Conversations | Conversation id tracking, `ctx.conversation.length/usage`, `setModel`, `setModelReasoningEffort` | v1 | `Ket.AI.Conversations` | — |
| Spend | Spend counters exposed to scripts (`ctx.spending` = env, `ctx.user.spending` = user, OD-04) and to the app API (`ai.spend.current`) | v1 | `Ket.AI.Budgets.Counters` | — |
| | Budgets (env/key/user/alias; block, downgrade, notify) **[added]** | v1 | `Ket.AI.Budgets` | Portkey, LiteLLM |
| | Rate limits rpm/tpm/concurrency per key/user/env **[added]** | v1 | `Ket.AI.Budgets.RateLimit` | — |
| | Virtual keys `ket_vk_` with alias allowlist + budget **[added]** | v1 | `Ket.AI.Budgets` | Portkey |
| | Signed end-user tokens for client-side `vk` use **[added]** | v1 | `Ket.AI.Auth` | — |
| Keys | Provider connections with the install's own credentials (encrypted), env-level or org-wide | v1 | `Ket.AI.Providers` | OpenRouter BYOK |
| Observability | Request log, cost, latency, TTFT, tokens, cache stats | v1 | `Ket.AI.Observe` | Helicone, Langfuse |
| | Custom properties/tags, user attribution, per-user cost **[added]** | v1 | `Ket.AI.Observe` | Helicone |
| | Traces/spans grouping (`ket-trace-id`, OTel GenAI attributes) **[added]** | v1 | `Ket.AI.Observe` | Langfuse |
| | Prompt/response logging with PII redaction (regex + custom detectors, upstream redaction) + per-user opt-out | v1 | `Ket.AI.Redact` | — |
| | Log level: admin-set env default + per request (`ctx.logMode` from scripts, `ket-log` from `sk` callers, OD-55) | v1 | `Ket.AI.Observe` | — |
| Satisfaction | Interaction signals SDK (`@ket/js` `ai` module capturing `$ai_interaction`, `@ket/react` `useAIMessage`) — owner-listed | v1 | `packages/sdk-js` | — |
| | Estimator: v0 heuristic, learned per-project model, `source=estimated` feedback rows, prefilled `<AIFeedback>` widget, evaluation dashboard — owner-listed, all v1 (OD-12) | v1 | `Ket.AI.Satisfaction`, `Ket.Feedback` | — |
| | Sampled LLM judge, opt-in (OD-60) | v1 | `Ket.AI.Satisfaction` | — |
| Guardrails | PII block/redact, deny-lists, max cost/tokens, JSON-schema output check **[added]** | v1 | `Ket.AI.Guardrails` | Portkey |
| | Moderation/prompt-injection via model or provider moderation endpoint **[added]** | later | `Ket.AI.Guardrails` | — |
| Prompts | Managed prompts, versions, env labels, variables **[added]** (OD-14) | v1 | `Ket.AI.Prompts` | Langfuse |
| | Playground (multi-model compare, replay logged request) **[added]** (OD-14) | v1 | `Ket.AI.Playground` | Helicone |
| Evals | Datasets, evaluators (exact/regex/schema/LLM-judge/script), runs, online sampled evals **[added]** | later | `Ket.AI.Evals` | Langfuse |
| AI-native | Every AI action is an Op → secret-key REST + MCP + agent tools, including everything scripts can do (smartDecide, conversation overrides, spend reads, estimates) (R-3) | v1 | `Ket.Ops.AI.*` | — |

Decided
- Spend counters and budget enforcement both ship in v1 (OD-56, R-2).

Risks
- This scope is a superset of Portkey and Helicone combined. Mitigation: build order inside v1 is passthrough → translation → routing/hooks → spend/budgets → logging → satisfaction → prompts/playground/guardrails; "later" rows stay later.

---

## 2. Public surface

### 2.1 Endpoints (AI listener, port 8080)

Public addressing (OD-86): the AI proxy and ingest share one hostname, split by path. The reverse proxy in front of Ket (Caddy, nginx or a load balancer; example configs in the deploy docs) routes `/ai/*` to port 8080 and `/i/*`, `/f/*`, `/c/*` to the edge port 8081, and terminates client TLS (OD-59). Isolation between long streams and short ingest requests holds because the two never share a listener:
- `KetWeb.AI` and `KetWeb.Edge` are separate Bandit/ThousandIsland servers, each with its own acceptor pool and `max_connections` (AI default 12 000, `KET_AI_MAX_CONNECTIONS`; edge has its own, 01 §2.3). A stream storm fills the AI cap and gets `503` at accept; ingest acceptors are untouched.
- Schedulers are shared (one BEAM). AI relay processes are blocked in socket reads almost all the time, and per-chunk CPU is budgeted (§19 AI6). Concurrency limits per key/env (§10.3) bound how much CPU one caller's streams can take. For full separation, run the `ai` role on its own nodes with `KET_ROLES` (01 D2); the path routing stays the same.
- A request to an edge path on 8080 or to `/ai/*` on 8081 gets `404`, so a misconfigured proxy fails loudly instead of mixing traffic.

| Method + path | Shape | Tier | Notes |
|---|---|---|---|
| `POST /ai/v1/chat/completions` | OpenAI Chat | v1 | OpenAI SDK `baseURL = https://<ket>/ai/v1` |
| `POST /ai/v1/responses` | OpenAI Responses | v1 | `store: true` and `previous_interaction`-style server state → `400 unsupported_feature` |
| `POST /ai/v1/messages` | Anthropic Messages | v1 | Anthropic SDK `baseURL = https://<ket>/ai` |
| `POST /ai/v1/messages/count_tokens` | Anthropic | v1 | proxied to Anthropic-native targets. Other targets get an estimate with `ket-estimated: 1` |
| `POST /ai/v1beta/models/{model}:generateContent` | Gemini | v1 | Google GenAI SDK `baseUrl = https://<ket>/ai`. New route prefix, see §22 |
| `POST /ai/v1beta/models/{model}:streamGenerateContent?alt=sse` | Gemini | v1 | Only `alt=sse` is supported. JSON-array streaming → `400` |
| `POST /ai/v1/embeddings` | OpenAI | v1 | |
| `GET /ai/v1/models` | OpenAI list | v1 | aliases + `provider/model` entries with direct access on (§2.2) that the key may use |
| `GET /ai/v1/generation?id=air_…` | OpenRouter-style stats | v1 | cost/usage lookup after the fact (reads CH; not hot path) |

Auth: the Ket key can arrive in any of `Authorization: Bearer`, `x-api-key` (Anthropic SDK) or `x-goog-api-key` / `?key=` (Google SDK). Accepted kinds are `ket_sk_` and `ket_vk_`. A `ket_pk_` key gets `403 forbidden`. Lookup is ETS by SHA-256 (01 §4.3).

### 2.2 Ket request extensions

Headers win over body fields. They are all optional.

| Header | Body equivalent | Meaning |
|---|---|---|
| `ket-user-id` | OA `user`, OA `safety_identifier`, AN `metadata.user_id` | `app_user_id` (≤ 200 B). Resolved to `usr_` asynchronously; never blocks |
| `ket-anonymous-id` | — | anonymous id |
| `ket-session-id` | — | end-user analytics session (`ses_`), set by `@ket/js` `ket.ai.headers()` so AI requests join the session timeline |
| `ket-user-token` | — | The **Ket user token** of 01 §4.7 (HS256 `{sub, env, iat, exp, kid}`, signed with the env identity secret; one mechanism for all pk/client traffic). **Required** for client-side `vk` use so `ket-user-id` cannot be spoofed; marks `ai_requests.identity_verified` |
| `ket-conversation-id` | `session_id`, `x-session-id` (OpenRouter; body wins; ≤ 256 chars) | app's conversation id → `cnv_` |
| `ket-message-id` | — | optional client-chosen `msg_…` (UUIDv7, so the frontend can report signals without plumbing), else generated |
| `ket-client` | — | client slug (`server`, `web`) → `ctx.client` |
| `ket-properties` | OA `metadata` (string map) | JSON object ≤ 4 KB → `ai_requests.properties` |
| `ket-trace-id` / `ket-parent-id` | — | trace grouping (v1) |
| `ket-log` | — | `none` \| `metadata` \| `full`, for this request (OD-55). An `sk` caller may raise or lower the env default; a `vk` caller (end user) may only lower it. End-user opt-out still wins (§12.1). Scripts do the same with `ctx.logMode(level)` |
| `ket-cache` | — | response cache: `off` \| `on` \| `on;ttl=600`. `refresh` = bypass the read but write the result |
| `ket-translation` | — | `strict` (default) \| `lenient`. Default `lenient` when the model is `ket.auto` (OD-64) |
| `ket-on-client-abort` | — | `cancel` \| `drain` for this request (OD-61, §3.6). `sk` only; ignored for `vk` |
| `ket-timeout-ms` | — | total deadline, capped by the alias config |
| `ket-route` | — | debug: pin to a target `prv_…/upstream_model`. Needs `sk` and permission `ai:debug` |

Model naming in the `model` field (or Gemini path segment):
- `<alias_slug>`, for example `cheaper`, `default`, `getUserHookedIntoProduct__smarterModel`. Resolves through the env alias mapping.
- `<provider_kind>/<upstream_model>`, for example `anthropic/claude-sonnet-5-5`, `openrouter/deepseek/deepseek-v3.2`. This is direct access: it goes to the first env connection of that kind, then the first org-wide one. It is allowed only for models whose **direct access** toggle is on in this env (OD-57): a per-model switch in the dashboard catalog browser, stored in `ai_direct_models` (§17.1), Op `ai.direct_models.set`, default off. A `vk` key additionally needs `allow_raw_models` (§10.4). Otherwise `403 model_not_allowed`.
- `ket.auto`: smartDecide across all aliases that have a usage description, pinned per conversation (§8.4).
- `ket/prompt:<slug>[@label]`: managed prompt (§15).
- Empty or missing `model`: alias `default`. `ket.auto` is used only when named, or when a routing rule routes `default` to it.

### 2.3 Response headers

`ket-request-id: air_…`, `ket-conversation-id: cnv_…`, `ket-message-id: msg_…`, `ket-model: <alias>`, `ket-provider: <prv_…>`, `ket-upstream-model`, `ket-attempts: 1`, `ket-cache: miss|hit|bypass|semantic`, `ket-route-reason: alias|rule:<rtr_id>|hook|conversation|sticky|fallback`, and `ket-warning` (repeatable). Upstream rate-limit headers are passed through renamed `ket-upstream-ratelimit-*`. Our own limits use the IETF `ratelimit-*` names (01 §9.4).

The response body keeps the upstream's `model` value, so clients see the real model. In OA-format bodies Ket adds OpenRouter-shaped usage fields (§8.5).

### 2.4 Errors

Errors before the first byte use the ingress format's native error envelope, so SDKs parse them. Inside it we add Ket's stable `code` (01 §9.2) and `request_id`. Examples:
- OpenAI: `{"error":{"message","type","code":"budget_exceeded","param":null,"ket_request_id":"air_…"}}`
- Anthropic: `{"type":"error","error":{"type":"rate_limit_error","message"},"ket":{"code","request_id"}}`
- Gemini: `{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message","details":[{"@type":"ket.dev/ErrorInfo","code","request_id"}]}}`

New AI codes, to add to 01 §9.2: `budget_exceeded` (402), `model_not_allowed` (403), `unknown_model` (404), `unsupported_feature` (400), `guardrail_blocked` (400), `no_healthy_target` (503), `upstream_timeout` (504), `context_length_exceeded` (400), `provider_auth_failed` (502).

Decided
- Raw `provider/model` access is a per-model, per-env dashboard toggle, default off (OD-57).

Risks
- Google's SDK URL layout (`/v1beta/...`) may change to `/v1`. We register both prefixes as aliases of the same controller **[verify current SDK default]**.

---

## 3. Request lifecycle, process model, streaming

### 3.1 Process model

- Bandit runs one process per connection, which handles the request. **No extra process per request.** The relay runs inside the Bandit process: `Finch.stream_while/5` runs its callback in the caller process ([Finch](https://finch.hexdocs.pm/Finch.html)), and `Plug.Conn.chunk/2` writes from that same process.
- Finch pools: one pool per `(scheme, host, port)` per provider connection, under `Ket.AI.Finch`. HTTP/1 `size: ceil(KET_AI_MAX_CONNECTIONS / schedulers)` (3 000 on the 4 vCPU reference), `count: schedulers` for streaming hosts, so one provider host can carry every allowed stream. HTTP/2 pools are used only for non-streaming calls to hosts marked `h2_ok`. Pools are pre-started for active connections at snapshot load, so TLS handshakes stay off the first request. `conn_max_idle_time: 55_000` stays below typical provider idle cutoffs of 60 s **[verify per provider]**.
- Long-lived per-node processes, all off the request path:
  - `Ket.AI.Router.Health` owns ETS `:ket_ai_health`, but counters are written with `:ets.update_counter` directly by request processes.
  - `Ket.AI.Budgets.Counters` handles spend gossip.
  - `Ket.AI.Observe.Sink` hands rows to `Ket.Ingest.WAL`.
  - `Ket.AI.Cache` is a Cachex instance.

### 3.2 Non-streaming sequence (passthrough case)

Timings are p50 for a 32 KB body.

1. Bandit reads the body. `read_length` is 64 KB per call. Bodies are capped at `ai_max_body_bytes` (default 32 MB, for images), otherwise `413`. [~150 µs]
2. `Ket.AI.Auth.authenticate/1` does an ETS key lookup and returns `%Ket.Actor{}` plus the env snapshot ref. [5 µs]
3. `Ket.AI.Formats.<F>.parse/2` uses `:json.decode/1` (OTP stdlib) to build `%Ket.AI.Request{raw, body_map, format, model, stream?, meta}`. `meta` carries `messages_length`, `has_tools`, `has_images`, `est_input_tokens = byte_size(text)/4`, the sticky key and user/conversation ids. [150 µs]
4. `Ket.AI.Budgets.check/2` checks ETS token buckets and spend counters. [≤ 10 µs]
5. `Ket.AI.Router.plan/2` resolves alias, rules, conversation override, hook (only if a deployment exists, using the ETS bitmap), the target list, sticky and scoring. Without a hook it takes [≤ 50 µs]. With a hook it adds §7.4.
6. `Ket.AI.Guardrails.pre/2` runs only if configured.
7. `Ket.AI.Providers.<P>.build/3` builds URL, headers and auth (SigV4 or OAuth token from cache), and the body. The body is the original bytes with top-level fields patched (`model`, `stream_options`, injected `prompt_cache_key`), by re-encoding the map. If bench shows re-encode is a bottleneck we switch to a byte splicer (§19 lever L2). [100 µs]
8. `Finch.request/3` runs, bounded by the attempt deadline. Retry and fallback happen on a retryable error (§7.7).
9. The response body is buffered (non-stream, cap 32 MB). `Ket.AI.Usage.extract/2` decodes only the `usage` / `usageMetadata` subtree: it locates the key with `:binary.match`, then decodes the whole body only if that fails. [≤ 50 µs]
10. Response cache write (if eligible), conversation update (async cast to the shard owner), counters update, guardrail post-check (if configured).
11. Send the response with Ket headers. If the body needed OpenRouter-shaped usage fields added (OA format only) we re-encode `usage` only, by splicing that object; for other formats the body is unchanged.
12. `Ket.AI.Observe.emit/2` builds an `ai_requests` row in RowBinary and appends it to the WAL in memory (≤ 5 µs). Body logging goes to `Ket.AI.Observe.BodyWriter` as an async cast.

Ket overhead is everything except step 8. It is measured per request as `ket_overhead_us` (§19).

### 3.3 Streaming sequence

Steps 1–7 are the same as non-streaming. Then:

8. `Finch.stream_while(req, pool, acc, fun)` on an HTTP/1 pool.
   - `{:status, s}`: if non-2xx, read the error body (≤ 64 KB), classify it, and either fall back (no bytes have reached the client yet) or return the error.
   - `{:headers, h}`: on the first 2xx, send client headers with `send_chunked(conn, 200)`. Content type is `text/event-stream`. We set `cache-control: no-cache` and `x-accel-buffering: no`.
   - `{:data, bin}`:
     - **Passthrough:** `Plug.Conn.chunk(conn, bin)` with the same binary. Then `Ket.AI.SSE.Scan.feed(scan_state, bin)` updates the usage, finish reason, first-token time and a capped capture buffer.
     - **Translation:** `Ket.AI.SSE.Parser.feed/2` → upstream events → `Translate.Stream.step/2` → ingress-format events → one `chunk/2` per upstream chunk, as iodata.
   - `chunk/2` returns `{:error, :closed}` → resolve the abort behavior (§3.6). `cancel`: `{:halt, acc}`; Finch cancels the request and closes the HTTP/1 connection ([Finch](https://finch.hexdocs.pm/Finch.html)), and usage is estimated (§3.5). `drain`: stop writing to the client and keep feeding the scanner until upstream EOF; usage is exact. Either way we record `status = client_aborted` and `abort_action`, and emit the satisfaction signal `abandon` server-side.
9. On upstream EOF we flush the scanner. Keepalive: if the upstream is silent for more than `ai_keepalive_ms` (default 15 s), Ket sends an SSE comment `: ping\n\n` to the client so intermediaries do not cut the stream. The request process is blocked in a passive socket read, so this needs a read timeout that does not abort the request. `Finch.stream_while` treats `receive_timeout` as fatal **[verify]**. The relay is therefore written on `Mint.HTTP1` in passive mode (`Ket.AI.Relay`, ~200 LOC): `Mint.HTTP.recv(conn, 0, keepalive_ms)`, then on `:timeout` send the ping and loop, up to `ttfb_timeout_ms` / `idle_timeout_ms`. Finch is still used for connection pooling of non-streaming calls. Spike S-AI-2 decides whether Finch alone suffices.
10. Post-processing as in non-streaming steps 10 and 12.

**Backpressure.** On HTTP/1 the Bandit process reads the upstream socket only when the previous `chunk/2` has returned. `chunk/2` blocks when the client's TCP send buffer is full. The kernel receive window to the provider then fills, and the provider slows down. No unbounded buffer exists anywhere. A slow-client guard closes the stream if a single `chunk/2` blocks longer than `ai_client_stall_ms` (default 60 s).

**Zero-copy.** Mint `{:data, bin}` binaries are refc sub-binaries. We pass them to the socket without concatenation. The scanner keeps only `tail` (the incomplete last SSE line, ≤ 64 KB cap; overflow → error), small counters, and the capture buffer (§12) as an iolist capped at `ai_capture_bytes` (default 256 KB). Beyond that cap, chunks are written to the body spool file and dropped from memory.

### 3.4 SSE scanner (passthrough usage extraction)

`Ket.AI.SSE.Scan` never JSON-decodes ordinary delta chunks.

| Upstream format | What we decode | How we find it |
|---|---|---|
| OpenAI Chat | the chunk whose JSON has non-null `"usage"`, and the last chunk with `finish_reason` | `:binary.match(bin, "\"usage\":{")` per chunk. We force `stream_options.include_usage = true` upstream, which is how OpenRouter behaves: it always includes usage ([OpenRouter usage](https://openrouter.ai/docs/guides/administration/usage-accounting)) |
| OpenAI Responses | the `response.completed` / `response.incomplete` event | `event:` line match |
| Anthropic | `message_start` (input + cache usage) and `message_delta` (output usage, stop_reason) | `event:` line match |
| Gemini | the last `data:` event (`usageMetadata`, `finishReason`) | keep the last event bytes, decode at EOF |

First-token time is the first `{:data, _}` containing a content delta. That is approximated as the first data chunk after `message_start` (Anthropic) or the first chunk for the others.

### 3.5 Partial usage on abort or mid-stream failure

Input tokens come from `message_start` (Anthropic) or from the estimate (`est_input_tokens`). Output tokens are estimated as `captured_text_bytes / 4` (the capture buffer keeps a running count of content bytes only for this purpose, using a cheap `"content":"` / `"text":"` byte count). The row is marked `usage_estimated = 1`. Mid-stream upstream failure → emit an error event in the ingress format:
- OA: `data: {"error":{…}}\n\n` then `data: [DONE]`
- AN: `event: error\ndata: {"type":"error","error":{…}}`
- GM: `data: {"error":{…}}`

### 3.6 Client-abort behavior (OD-61)

`cancel` (default) stops generation and saves tokens; providers bill what was generated. `drain` keeps reading upstream after the client leaves, which costs the rest of the generation but gives exact usage, a complete logged response, a response-cache entry, and a finished assistant turn for apps that resume. Resolution order, first set wins:
1. Per request: the script effect `ai.set_abort_behavior` (`ctx.setAbortBehavior("drain")` in `initialPickModel`, `newMessage` or `beforeSend`), or the header `ket-on-client-abort` from an `sk` caller.
2. Per model: the alias env mapping field `on_client_abort` (§17.1), or the direct-model row for `provider/model` requests. The value is `"cancel"`, `"drain"`, or `{"when": "<KEX>"}`: a KEX boolean (05 §3) evaluated at abort time, `true` → drain. Variables: everything routing rules see (§7.2) plus `stream.elapsed_ms` and `stream.output_tokens_est`. Example: `stream.output_tokens_est > 2000 || request.properties.resumable == "1"`.
3. Default `cancel`.

Bounds on `drain`: it ends at upstream EOF or at `ai_drain_max_ms` (env setting, default 300 s), whichever is first; the request's `max_tokens` caps the cost. A draining request keeps its relay process and its concurrency slot (§10.3) until it ends. `ai_requests.abort_action` records `cancel | drain | drain_cut` (`drain_cut` = stopped at the time cap).

Risks
- Erlang `:ssl` memory per connection dominates the 64 KB/stream budget. See §19 spike **S-AI-1**. Mitigation: client TLS is terminated at the reverse proxy (OD-59, required for the published stream numbers), so Ket holds one TLS socket per stream (upstream). Upstream connections are reused for sequential requests in the pool.
- `drain` on a model that returns long reasoning can cost much more than the user saw. The dashboard shows drained cost separately (`abort_action='drain'`).

---

## 4. Providers (targets)

### 4.1 Behaviour

```elixir
defmodule Ket.AI.Provider do
  @type conn :: %Ket.AI.ProviderConnection{}         # compiled from ai_provider_connections
  @callback kind() :: atom()                          # :openrouter | :anthropic | :gemini | :openai_compat | :bedrock | :vertex | :azure
  @callback formats(conn, upstream_model :: String.t()) :: [Ket.AI.format()]   # native formats, preferred first
  @callback build(conn, Ket.AI.Attempt.t(), body :: iodata()) ::
              {:ok, %Finch.Request{}} | {:error, Ket.Error.t()}
  @callback classify_error(status :: pos_integer(), headers :: list(), body :: binary()) ::
              {:retry | :fallback | :fatal, code :: atom(), retry_after_ms :: non_neg_integer() | nil}
  @callback cache_profile(conn, upstream_model :: String.t()) :: Ket.AI.PromptCache.profile()
  @callback health_probe(conn) :: {:ok, latency_us} | {:error, term}   # cheap GET (models list) for half-open probes
end
```

### 4.2 Targets

| Kind | Native formats | Auth | Notes |
|---|---|---|---|
| `openrouter` | `oa_chat`, `oa_resp`; `an_msg` **[verify OpenRouter Anthropic-compatible endpoint exists; else translate]** | Bearer | Ket forwards `session_id` so OpenRouter's own sticky routing works. Its `usage.cost` is taken as the authoritative upstream cost. Ket's `provider{}` fields are stripped (Ket routes) unless the alias target sets `forward_provider_prefs: true` |
| `anthropic` | `an_msg` | `x-api-key` + `anthropic-version` | Client `anthropic-version` / `anthropic-beta` headers are forwarded on passthrough. Translation pins the connection's configured version |
| `gemini` | `gm_gen` | `x-goog-api-key` | Native, not the OpenAI-compat endpoint, because native preserves thought signatures and cache control |
| `openai_compat` | `oa_chat` (+ `oa_resp` if `supports_responses`) | Bearer or custom header | Presets: OpenAI, Groq, Together, DeepSeek, xAI, Mistral, Fireworks, vLLM, Ollama, LM Studio. Private-network base URLs (a LAN vLLM or Ollama) are allowed by default: connections are created by trusted admins (R-1, OD-29) |
| `bedrock` v1 | `an_msg` for Claude, `oa_chat` for others, both on `bedrock-mantle.{region}.api.aws` | Bedrock API key (Bearer) or SigV4 | [AWS Messages on Mantle](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-messages-api.html). SigV4 via `aws_signature` hex **[verify package/maintenance; fallback: ~150 LOC in-house SigV4]**. Mantle first (OD-62); Converse on `bedrock-runtime` for models not on Mantle is **later** |
| `vertex` v1 | `gm_gen` (Gemini), `an_msg` (Claude via `:streamRawPredict`, model in URL, body `anthropic_version: "vertex-2023-10-16"`) **[verify]** | OAuth2 access token from a service account; `goth` hex **[verify maintenance]**; tokens cached in ETS, refreshed at 80 % TTL | |
| `azure` v1 | `oa_chat`, `oa_resp` (`/openai/v1/…`) **[verify v1 path]** | `api-key` or Entra token | deployment name = upstream model |

### 4.3 Provider connection snapshot

`Ket.AI.ProviderConnection` is compiled into the env AI snapshot (`{:ai, env_id}` in `:ket_cfg`). It holds the decrypted credential as a binary kept only in that ETS entry; the snapshot loader runs `Ket.Vault.decrypt` once per load. The credential is never logged and is redacted from `:observer` with a `Ket.Redacted` wrapper struct that implements `Inspect`.

Decided
- Bedrock: Mantle in v1, Converse later (OD-62).

Risks
- Provider API drift (new params, new stream events). Mitigation: passthrough is format-agnostic beyond the scanner. Unknown SSE events are relayed verbatim in passthrough and dropped with a counter in translation. The hand-run live smoke suite runs before each release (§21).

---

## 5. Translation

### 5.1 When translation happens

`Ket.AI.Translate.pick_format(ingress, target_formats)` returns the ingress format if the target supports it natively (passthrough), else the target's preferred format (translate). Translation goes `ingress → IR → egress`, and the response goes `egress → IR → ingress`. Streams use a per-event state machine.

### 5.2 IR (canonical)

```elixir
%Ket.AI.IR.Request{
  model: String.t(), system: [Block.t()], messages: [Message.t()],      # Message: role :user|:assistant|:tool|:system (mid-conversation)
  tools: [Tool.t()], tool_choice: :auto | :none | :required | {:tool, name},
  parallel_tools: boolean | nil, response_format: nil | {:json_schema, schema, strict?} | :json_object,
  reasoning: %{effort: :minimal | :low | :medium | :high | :xhigh | :max | nil, max_tokens: integer | nil, summary: :auto | :none | nil},
  sampling: %{temperature, top_p, top_k, stop, seed, presence_penalty, frequency_penalty, logprobs},
  max_output_tokens: integer | nil, cache: %{auto: nil | ttl, key: String.t() | nil},
  metadata: map, passthrough_extra: %{format => map}                     # unknown fields, kept for same-family egress
}
# Block: {:text, bin, cache} | {:image, source, cache} | {:document, source, cache} | {:audio, source}
#        | {:tool_use, id, name, input_map} | {:tool_result, id, name, [Block], is_error}
#        | {:reasoning, provider_family, opaque_map}     # signatures/encrypted reasoning; replayed only to same family
# cache: nil | %{ttl: :m5 | :h1 | :m30 | :h12}
```

### 5.3 Matrix (request side)

OA = OpenAI Chat, RS = OpenAI Responses, AN = Anthropic Messages, GM = Gemini generateContent.

| Feature | OA | AN | GM | Cross-format rule |
|---|---|---|---|---|
| System prompt | `messages[role=system\|developer]` | top-level `system` (string \| blocks) | `systemInstruction.parts` | Leading system messages → top-level. Mid-conversation OA system → AN mid-conversation `role:"system"` where the target model supports it (catalog flag), else merged into top-level system with `ket-warning: system_merged` (breaks prefix caching) |
| Roles | user/assistant/tool | user/assistant | user/model | `tool` messages → AN `tool_result` blocks in a user turn / GM `functionResponse` parts. Consecutive same-role turns are merged for AN/GM |
| Text | string \| `[{type:text}]` | `text` block | `{text}` part | 1:1 |
| Images | `image_url{url: data:… \| https:…, detail}` | `image{source:{type:base64\|url}}` | `inlineData{mimeType,data}` \| `fileData{fileUri}` | https URL → AN url source; GM: Ket fetches through `Ket.Egress` (SSRF guard, 20 MB cap) and inlines. `detail` is dropped (no equivalent), with a warning |
| PDF / files | `file{file_data}` | `document{source}` | `inlineData application/pdf` | 1:1 for base64; file ids (provider Files APIs) → `400 unsupported_feature` cross-format |
| Audio input | `input_audio` | — | `inlineData audio/*` | to AN → `400 unsupported_feature` |
| Tool defs | `tools[{type:function,function:{name,description,parameters,strict}}]` | `tools[{name,description,input_schema,strict}]` | `tools[{functionDeclarations:[{name,description,parametersJsonSchema}]}]` **[verify field; older: `parameters` OpenAPI subset]** | JSON Schema passed through; for GM the `parameters` fallback strips unsupported keywords (`$ref`, `oneOf`) with a warning |
| Tool choice | `auto\|none\|required\|{function}` | `auto\|none\|any\|tool` | `functionCallingConfig.mode AUTO\|NONE\|ANY` + `allowedFunctionNames` | `required` → AN `any`. Some current Claude models reject `any`/`tool` with 400; the catalog flag `forced_tool_choice: false` → `400 unsupported_feature` in strict, or `auto` + warning in lenient |
| Assistant tool calls | `tool_calls[{id,function:{name,arguments: json string}}]` | `tool_use{id,name,input}` | `functionCall{name,args,id}` (+ `thoughtSignature`) | `arguments` string ↔ object via `:json`. Invalid JSON arguments → passed as `{"_raw": "…"}` with a warning |
| Tool results | `role:tool, tool_call_id, content` | `tool_result{tool_use_id, content, is_error}` | `functionResponse{name, response}` | GM needs `name`: rebuilt from the id→name map built over history |
| Parallel tools | `parallel_tool_calls` | `tool_choice.disable_parallel_tool_use` | — | GM: ignored with a warning |
| Structured output | `response_format{type:json_schema}` | `output_config.format` | `responseMimeType` + `responseJsonSchema` **[verify]** | 1:1 |
| Reasoning effort | `reasoning_effort` / OpenRouter `reasoning{effort,max_tokens,exclude}` | `thinking{type:"adaptive"}` + `output_config.effort` | `thinkingConfig.thinkingLevel` (or `thinkingBudget` on 2.5) | Canonical `minimal\|low\|medium\|high\|xhigh\|max`, clamped per catalog `effort_levels` (e.g. AN has no `minimal` → `low`). `max_tokens` budgets → AN only on models still accepting `budget_tokens` (catalog flag), else mapped to the nearest effort |
| Reasoning replay | OpenRouter `reasoning_details[]` (`reasoning.text` + `signature`, `reasoning.encrypted`, `reasoning.summary`) ([OpenRouter reasoning](https://openrouter.ai/docs/use-cases/reasoning-tokens)) | `thinking{thinking,signature}`, `redacted_thinking` | parts `thought:true` + `thoughtSignature` | Replayed verbatim to the same provider family. Cross-family it is dropped (foreign signatures are invalid). GM 3+ **requires** signatures on function-call turns; foreign history into GM → we use Gemini's documented dummy-signature value for transferred history **[verify name/value]**, else `400 unsupported_feature` |
| Cache markers | content-part `cache_control` (OpenRouter extension), `prompt_cache_key`, `prompt_cache_options`, `prompt_cache_breakpoint` | `cache_control{type,ttl}` per block + top-level | implicit; explicit = `cachedContents` | §8.3 |
| Sampling | temperature, top_p, stop, seed, penalties, logprobs, n | temperature/top_p/top_k only on models/API versions that accept them | `generationConfig.*`, `candidateCount` | Unsupported → dropped with a warning (OpenRouter default). `provider.require_parameters: true` or `ket-translation: strict-params` → 400. `n>1` to AN → 400 |
| Max tokens | `max_tokens` / `max_completion_tokens` | `max_tokens` (required) | `maxOutputTokens` | AN default = catalog `default_max_tokens` (16 000 non-stream / 64 000 stream, capped at model max) |
| Built-in/server tools | RS built-ins | AN server tools (web search, code exec) | `googleSearch`, `codeExecution` | passthrough only; cross-format → 400 |
| User id | `user` / `safety_identifier` | `metadata.user_id` | — | forwarded as the hashed app user id (SHA-256 of env salt + id), never raw |

**Parameter support matrix (generated).** `Ket.AI.Catalog` generates `priv/ai/param_matrix.json` per provider × model × API version from catalog flags; the docs page "Parameter support" and the translator both read it. Rows that matter for scripts (`setParams`, `ai.complete`, `smartDecide`) and for OpenAI-shaped clients hitting Anthropic. Facts re-verified at kickoff against provider docs **[verify]**; current Anthropic guidance for Opus 5.5 is that non-default `temperature`/`top_p`/`top_k` are rejected and effort levels are `low`…`max` ([Opus 5.5 migration guide](https://platform.claude.com/docs/en/models/opus-5-5/migration-guide)).

| Parameter | OpenAI-compatible / OpenRouter | Anthropic (current models, API version pinned per connection) | Gemini | Ket behavior when unsupported |
|---|---|---|---|---|
| `temperature`, `top_p`, `top_k` | passthrough | rejected on current models (catalog `sampling: false`) | passthrough | **dropped**; response header `x-ket-dropped-params: temperature,top_p`; `ai_requests.dropped_params` column; strict mode (`ket-translation: strict-params` or `provider.require_parameters`) → `400 unsupported_feature` |
| `reasoning_effort` `none` / `minimal` | passthrough where the model lists them | no `none`/`minimal` | `thinkingLevel` nearest | **clamped** to the model's lowest level (Anthropic: `low`); header `x-ket-clamped-params: reasoning_effort=low` |
| `reasoning_effort` `xhigh` / `max` | model-dependent | supported (`low`…`max`); raise `max_tokens` ≥ 64k for these | nearest | clamped down to the model's highest level |
| Thinking disabled (`reasoning_effort: none`, `thinking: {type: disabled}`) | passthrough | not allowed on models with catalog `thinking_required: true` (e.g. Opus 5.5) **[verify]** | — | clamped to the lowest effort; header as above |
| Forced `tool_choice` (`required`, `{function}`) | passthrough | rejected on models with `forced_tool_choice: false` **[verify per model]** | `ANY` | lenient: `auto` + `strict: true` on tools + header `x-ket-clamped-params: tool_choice=auto`; strict (`ket-translation: strict`) → `400 unsupported_feature` |
| `n > 1` | passthrough | — | `candidateCount` | `400 unsupported_feature` |

The same table drives script typing hints: `setParams({temperature})` on an Anthropic-routed request is accepted, recorded as dropped in the invocation log, and never errors the hook.

### 5.4 Matrix (response / stream side)

| Item | OA | AN | GM |
|---|---|---|---|
| Stream start | first chunk `role:"assistant"` | `message_start` | first chunk |
| Text delta | `choices[0].delta.content` | `content_block_delta{text_delta}` | `candidates[0].content.parts[].text` |
| Tool call delta | `delta.tool_calls[{index,id,function:{name,arguments}}]` (args streamed) | `content_block_start{tool_use}` + `input_json_delta` | whole `functionCall` in one chunk |
| Reasoning delta | `delta.reasoning` + `delta.reasoning_details` (OpenRouter) | `thinking_delta`, `signature_delta` | parts `thought:true` |
| Stop reason | `stop\|length\|tool_calls\|content_filter` | `end_turn\|max_tokens\|tool_use\|stop_sequence\|refusal\|pause_turn` | `STOP\|MAX_TOKENS\|SAFETY\|RECITATION\|…` |
| Usage | final chunk `usage` | `message_start.usage` + `message_delta.usage` | `usageMetadata` |
| End | `data: [DONE]` | `message_stop` | EOF |

Stop-reason map: `end_turn|stop_sequence|STOP → stop`, `max_tokens|MAX_TOKENS → length`, `tool_use → tool_calls`, `refusal|SAFETY|RECITATION → content_filter`. `pause_turn` (AN server tools) → only in passthrough. Translated streams synthesize the target's framing: for AN egress from OA, `content_block_start/stop` indices are tracked in `Translate.Stream` state, which stays ≤ 1 KB plus open tool-arg buffers.

### 5.5 Usage normalization (IR)

`%Usage{input, output, cache_read, cache_write_5m, cache_write_1h, cache_write_30m, cache_write_12h, reasoning, audio_in, images_in, upstream_cost_micros}` plus a `usage_estimated` flag. The mapping:
- AN: `input = input_tokens`. `cache_read_input_tokens` and `cache_creation.ephemeral_{5m,1h}_input_tokens` are mapped separately. Total prompt = sum.
- OA: `input = prompt_tokens - cached_tokens - cache_write_tokens`. `cache_write_tokens_details.ttl_30m_tokens/ttl_12h_tokens` if present ([OpenAI caching](https://developers.openai.com/api/docs/guides/prompt-caching)).
- GM: `promptTokenCount - cachedContentTokenCount`, `thoughtsTokenCount → reasoning`.
- OpenRouter: also `usage.cost` (USD) → `upstream_cost_micros`.

Decided
- Lenient translation is the default for `ket.auto` only (auto routing may pick a target the client's format does not fully map to); every other request is strict unless it sends `ket-translation: lenient` (OD-64).

Risks
- The translation surface is large and drifts with every provider release. Mitigation: golden-fixture conformance suite per cell of the matrix (§21), and the capability table is generated from code so the docs never lie.

---

## 6. Model registry, catalog, aliases

### 6.1 Catalog (`Ket.AI.Catalog`)

One row per `(provider_kind, upstream_model)`:
- context window and max output
- pricing in integer **micro-USD per million tokens**: `price_input`, `price_output`, `price_cache_read`, `price_cache_write_5m`, `price_cache_write_1h`, `price_cache_write_30m`, `price_cache_write_12h`, `price_request`, `price_image`
- `cache_mode`: `explicit_markers | automatic | implicit | none`
- `cache_min_tokens`
- capabilities: `tools, vision, pdf, audio, json_schema, reasoning, effort_levels[], forced_tool_choice, sampling_params, mid_conversation_system, budget_tokens`
- `formats`

Sources, in priority order: per-org overrides (`ai_catalog_overrides`), then the daily `Ket.AI.Jobs.CatalogSync` from OpenRouter's public models endpoint for OpenRouter models **[verify response fields include cache pricing]**, then `priv/ai/catalog.json` shipped and updated each release. Sync runs only if `KET_AI_CATALOG_SYNC=true` (default true; air-gapped installs disable it). Prices carry `effective_from`, so historical cost recomputation is exact.

### 6.2 Aliases (project-level definition, env-level mapping)

- The definition `mdl_` holds:
  - `slug`, `description`, and `usage_description`: free text such as "Strong reasoning, slow, use for multi-step analysis". It feeds `ctx.models.forDeciding()` and `ket.auto`. Max 500 chars.
  - `requires` capabilities, for example `["tools","vision"]`.
  - `default_params`, for example `{reasoning_effort: "medium", max_tokens: 4000}`.
  - `tags` (`cheap`, `smart`).
- The env mapping holds:
  - `targets[]`: `{prv_id, upstream_model, weight (0–1000), priority (0 = first tier), params_override, max_rpm}`.
  - `strategy`: `priority_weighted` (default) | `lowest_cost` | `lowest_latency` | `balanced` (v1).
  - `retry`: `{max_attempts: 3, retry_on: [...], per_attempt_timeout_ms, ttfb_timeout_ms: 60_000}`.
  - `total_timeout_ms: 600_000`.
  - `sticky: true`.
  - `on_client_abort`: `"cancel"` (default) \| `"drain"` \| `{when: KEX}` (§3.6).
- Reserved aliases created per project: `default` (required) and `ket.decider` (decision model, §7.5). The whole `ket.` prefix is reserved (`ket.decider`, `ket.judge`, `ket.auto`, and the dashboard agent's `ket.agent.*` aliases, whose Fast/Smart mapping 07 owns per OD-66; 01 §15): `ai.aliases.create` rejects customer aliases starting with `ket.` (`invalid_input:reserved_alias`).
- Alias resolution is case-sensitive exact match in ETS. Unknown alias → direct-model rule (§2.2) → `404 unknown_model`.
- Aliases always have a project definition plus a per-env mapping, even for quick experiments (consistent with 01 §4.1); there are no env-only aliases.

Risks
- Stale prices make cost wrong. Mitigation: dashboard warning when `upstream_cost` reported by OpenRouter differs from computed cost by more than 5 % over 1 h.

---

## 7. Smart routing

### 7.1 Pipeline (normative order)

```
requested model ─▶ (1) resolve: alias | direct | ket.auto (pin, §8.4) | prompt
                ─▶ (2) env routing rules (first match wins)         → may replace alias, set params, deny
                ─▶ (3) hook ai.conversation.newMessage (sync, R-5)   → its conversation effects land before (3b)
                   (3b) conversation override (setModel / effort)   → replaces alias/params unless request used `ket-route`
                ─▶ (4) hook ai.onRequest.initialPickModel (sync)     → may return ModelRef | ModelRef[] (fallback chain) | void
                       └─ may call utils.smartDecide → decision model
                ─▶ (5) targets(alias) → filter: capabilities ⊇ request needs, context ≥ est tokens×1.1,
                       data policy (zdr/no-train), budget-allowed, key allowlist, breaker != open
                ─▶ (6) order: priority tiers → sticky pick (if eligible) → weighted/score pick → remaining as fallbacks
                ─▶ (7) attempt loop (§7.7); cross-alias fallback chain from (4) or OpenRouter `models[]`
```

Every stage appends to `route_trace` (a list of `{stage, decision, us}`). It is stored in `ai_requests.route_trace` and shown in the dashboard. This is how "why did this go to model X" gets answered.

### 7.2 Routing rules (`ai_routing_rules`, env-level, ordered)

- `when` is a KEX expression (OD-45, shared compiler `Ket.Flags.Expr`, §22).
- Available variables:
  - `request.model`, `request.format`, `request.messages_length`, `request.est_input_tokens`, `request.has_tools`, `request.has_images`, `request.stream`, `request.properties.*`
  - `user.props.*` from the shard profile cache, 5 ms deadline, else unknown
  - `user.cohorts`, `flag("<key>")`, `client`, `key.name`
  - `conversation.length`, `conversation.tokens`
  - `spending.{day|month}.{requests|tokens|cost_micros}` (environment) and `user.spending.{day|month}.*` (that user), the same split as scripts (OD-04)
- `then` is `{route: alias} | {params: {...}} | {deny: code}`.
- Compiled to a match function in the snapshot. Eval budget ≤ 20 µs for 50 rules.

### 7.3 Hook: `ai.onRequest.initialPickModel`

- It is invoked only when the env has an active deployment for the hook (ETS bitmap).
- The ctx is built from data already in memory. `ctx.user.id`/`appId` are derived synchronously from headers (02 §8.1); `ctx.user.props` comes from the profile cache with a ≤ 5 ms prefetch wait (03 `HookOptions.prefetch.props`, default on for `ai.onRequest.*`); `ctx.user` is null only when the request names no user. Full `messages` are included only if the hook declares `needs: ["messages"]`. Otherwise only `lastUserMessage` (truncated to 4 KB) and summary fields are sent. This keeps the invoke body ≤ 16 KB.
- The return value is a ModelRef, a ModelRef array (fallback chain), or `undefined` (keep the current choice).
- Effects returned (`ai.set_params`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`, `ai.conversation.*`) are applied in order after the return value.
- Deadline: the hook's `timeoutMs` (default 50 ms, max 500 ms; **default 400 ms, max 1000 ms when the script declares `capabilities({ai:["decide"]})`**, set at manifest extraction, 03 §6.2; the deploy diff shows the TTFT cost). On timeout or error the hook fails open (the choice from stage 3 stands), the row records `hook_status=timeout|error`, and the circuit breaker opens after 5 consecutive failures for 30 s.

### 7.4 Sync-hook latency accounting

Added latency = ctx build (≤ 100 µs) + invoke (P11 warm p99 5 ms) + bridge calls the script makes (P13 p99 1.5 ms each) + effect apply (≤ 20 µs). The budget "≤ 15 ms p99 with a trivial sync hook" (§19) assumes ≤ 2 bridge calls and one sync hook. A request that runs both `ai.conversation.newMessage` and `initialPickModel` pays the invoke twice; the deploy diff shows the sum. smartDecide adds the decision-model latency (§7.5), which is bounded by its own deadline.

### 7.5 `utils.smartDecide` (bridge op `ai.smart_decide`)

Implemented by `Ket.AI.Decide.run/2` on the Elixir side:
1. Input: `{mode: "pickModel" | "classify" | "boolean", models?: DecidingSet, labels?: string[], question?: string, input?: string, instructions?: string, timeoutMs?: number}`. For `pickModel` the default `input` is ctx `lastUserMessage` plus summary fields (messages length, has tools/images, est tokens).
2. Cache: Cachex key `sha256(env, mode, candidate_set_version, normalize(input), instructions)`, TTL 10 min. A hit returns in ≤ 1 ms (bridge round trip included).
3. On miss it makes an internal proxy call to alias `ket.decider` (default mapping: the cheapest catalog model with `json_schema` capability in the env's connections; owner configures). It is non-streaming with structured output: schema `{"type":"object","properties":{"choice":{"enum":[…aliases]},"confidence":{"type":"number"}},"required":["choice"]}`, `max_tokens: 50`, effort `minimal` (clamped per target: `low` on Anthropic, §5.3). The system prompt lists candidates as `- <alias>: <usage_description> [cost: $, latency: fast|med|slow, caps]` (from `forDeciding()`). The decision call is logged as `ai_requests` with `origin = 'ket_feature'`, `purpose = 'decision'` and `parent_request_id`.
4. Deadline: `timeoutMs` default 300 ms, capped by the remaining hook deadline (≥ 400 ms by default for `ai:["decide"]` scripts, so the default fits). On timeout it resolves `undefined` (the script then keeps the requested model) and the invocation log records `decision=timeout`.
5. Prompt caching: the candidate-list system prompt is byte-stable per `candidate_set_version`, so decision calls hit the provider prompt cache.

### 7.6 Target selection and load balancing

For each candidate target `t` in the highest non-empty priority tier:
- `health(t) ∈ [0,1]` from the breaker (closed 1.0, half-open 0.1, degraded-by-remote-hint 0.3, open 0)
- `throttle(t) = 0` while a 429 `retry-after` is active
- `eff_price(t) = price_input × (1 − hit_rate(t) × (1 − price_cache_read/price_input)) + price_output × out_ratio`, where `hit_rate` and `out_ratio` are EWMAs per target per env
- `lat(t)` = EWMA TTFT (ms)
- Weight by strategy:
  - `priority_weighted`: `w = weight × health × throttle`
  - `lowest_cost`: `w = health × throttle / eff_price^2`
  - `lowest_latency`: `w = health × throttle / lat^2`
  - `balanced`: `w = weight × health × throttle / (eff_price × lat)`
- Pick with weighted random (`:rand.uniform` against the cumulative weights). The remaining targets, ordered by weight, become the fallback list, then lower priority tiers follow.

This matches OpenRouter's documented "random weighted by share, inputs effective price adjusted for cache hit rate, throughput, TTFT, 429 rate, reliability" ([OpenRouter provider selection](https://openrouter.ai/docs/guides/routing/provider-selection)). Inverse-square weighting is our choice; OpenRouter does not document a formula.

### 7.7 Attempts, retries, fallbacks

- Classification (`Provider.classify_error/3`):
  - `connect/TLS error`, `408`, `500`, `502`, `503`, `504`, `529` (AN overloaded) → `:fallback`, and the breaker records a failure.
  - `429` → `:fallback`. The target is throttled for `retry-after`, capped at 60 s. Same-target retry happens only if it is the only target and `retry-after ≤ 2 s`.
  - `400 context_length` → `:fallback` to a target with a larger context (v1), else fatal.
  - `401/403` → `:fatal` with `provider_auth_failed`, and the breaker opens for 5 min with an alert.
  - Other `4xx` → `:fatal`, passed through.
- Attempts are retried only **before the first byte is sent to the client**. After that, the error is emitted mid-stream (§3.5).
- The loop is bounded by `max_attempts` (default 3) and `total_timeout_ms`. Per-attempt connect timeout is 2 s. `ttfb_timeout_ms` is per alias (reasoning models need minutes).
- OpenRouter `models: [a, b, c]` and hook-returned arrays define cross-alias fallback chains. Their targets are appended after the primary alias's targets.
- Every attempt is recorded in the row (`attempts` Nested). A fallback that changes provider or model sets `cache_reset_reason = 'fallback'` (owner's rule).

### 7.8 Health and circuit breakers (`Ket.AI.Router.Health`)

- ETS `:ket_ai_health` (`write_concurrency: true`). Key `{env_id | :global, prv_id, upstream_model}` → six 10 s buckets of `{reqs, errs, timeouts, r429, ttft_sum, ttft_n}`. EWMAs (α 0.2) are updated by the request process with `:ets.update_counter`, using fixed-point integers.
- Open when, in a 60 s window, `errs/reqs > 0.5` with `reqs ≥ 20`, or after 5 consecutive connect failures. Open duration is 30 s, doubling to a 5 min cap. Half-open allows 1 probe per 5 s via a CAS slot (`update_counter` with a threshold). Success closes the breaker.
- Cluster: state transitions broadcast on PubSub `ai_health:<prv_id>`. A remote "open" sets the local state to `degraded` (weight × 0.3), not open, so one node's network issue does not black-hole a provider cluster-wide.
- Background `health_probe` runs only for open or half-open targets (no idle probing, to avoid costs).
- Dashboard: live provider status via PubSub `tail:<env_id>:ai_health`.

Decided
- `ket.auto` is not an implicit default. A request without a model uses alias `default`; an env that wants auto routing for everything adds a routing rule `default → ket.auto` (§2.2).

Risks
- smartDecide adds a model call (latency + cost) per request on a cache miss. Mitigation: decision cache, low effort, a 300 ms deadline, and a dashboard showing decision cost as a share of total.

---

## 8. Caching

### 8.1 What OpenRouter does (researched 2026-11-20)

Source: [OpenRouter prompt caching](https://openrouter.ai/docs/guides/best-practices/prompt-caching), [usage accounting](https://openrouter.ai/docs/guides/administration/usage-accounting), [provider selection](https://openrouter.ai/docs/guides/routing/provider-selection).

- **Provider prompt caching passthrough.** Most providers cache automatically. Anthropic and Alibaba need per-block `cache_control: {"type":"ephemeral"}` (`"ttl":"1h"` for Anthropic 1 h). A **top-level** `cache_control` enables Anthropic automatic caching. Anthropic allows at most 4 breakpoints.
- **Gemini.** Implicit caching on 2.5+, with reads at 0.25×. Explicit `cache_control` writes cost input price + 5 minutes of storage, the 5 minute TTL is fixed, and **only the last breakpoint is used**.
- **OpenAI.** Automatic caching with a 1024-token minimum. GPT-5.6+ adds explicit `prompt_cache_breakpoint` on blocks and `prompt_cache_options{mode, ttl: "30m"|"12h"}`. OpenRouter maps `prompt_cache_breakpoint` to `cache_control` for Anthropic and Google. OpenAI's own docs confirm these fields and `prompt_cache_key`, with up to four cache writes per request ([OpenAI](https://developers.openai.com/api/docs/guides/prompt-caching)).
- **Sticky routing.**
  - Key: `session_id` (body) or `x-session-id` (header), body wins, ≤ 256 chars. Otherwise a hash of the first system/developer message plus the first non-system message. The fallback is `prompt_cache_key`.
  - Activation: without `session_id`, stickiness starts only after a cache hit. With it, stickiness starts on any successful request.
  - Expiry: 60 min of inactivity.
  - Conditions: it applies only when the provider's cache read is cheaper than input. It is disabled when `provider.order` is set.
- **Reporting.** `usage.prompt_tokens_details.cached_tokens`, `cache_write_tokens`, `usage.cost`, `cost_details.upstream_inference_cost`, and a `cache_discount` field. Usage is always included, and `stream_options.include_usage` is deprecated (no-op).

### 8.2 Ket design — provider prompt cache passthrough

- **Same-format passthrough**: markers are untouched. Anthropic `cache_control` (block and top-level), OpenAI `prompt_cache_*` fields, and Gemini `cachedContent` refs are all forwarded byte-for-byte.
- Ket never inserts content before a client's breakpoint. Header-only metadata (user id, properties) never enters the body except the hashed `user`/`metadata.user_id` field, which is not part of the cached prefix (AN `metadata` and OA `user` are not prompt content).
- **Managed prompts (§15) render variables after the last breakpoint by default.** The editor warns when a variable sits inside the cached prefix.

### 8.3 Cache marker translation (`Ket.AI.PromptCache`)

| Ingress marker | → AN target | → OA target | → GM target |
|---|---|---|---|
| OA content-part `cache_control{ttl?}` (OpenRouter extension) | block `cache_control` 1:1 (≤ 4; if more, keep the last 4 and warn) | removed (OA automatic); if model supports explicit → `prompt_cache_breakpoint{ttl: 30m}` | `cache_mode: explicit` models: explicit cache of prefix up to the **last** marker (§8.6); others: removed (implicit) |
| OA `prompt_cache_breakpoint` / `prompt_cache_options` | → `cache_control` (ttl `30m`→`5m` default, `12h`→`1h`) | 1:1 | as above |
| OA `prompt_cache_key` | dropped (AN has none); used as the sticky-key fallback | 1:1 | dropped; sticky fallback |
| AN block `cache_control` | 1:1 | → `prompt_cache_breakpoint` where supported, else removed | as first row |
| AN top-level `cache_control` | 1:1 | removed (automatic) | removed |
| GM `cachedContent` ref | → `400 unsupported_feature` (provider resource) | same | 1:1 |

Auto `prompt_cache_key` **[added]**: for OA-format targets where the client did not set one, Ket sets `prompt_cache_key = base32(sha256(env_id ‖ sticky_key))[0..31]`. This follows OpenAI's guidance to use stable per-group keys, and the ~15 rpm-per-key overflow note in the same docs ([OpenAI](https://developers.openai.com/api/docs/guides/prompt-caching)). For traffic above that rate per sticky key, Ket appends `-<n>` with `n = phash2(conversation_id, ceil(rpm/15))`. It can be disabled per alias.

### 8.4 Sticky routing (`Ket.AI.Router.Sticky`)

- **Key (identical to OpenRouter):** `session_id` / `x-session-id` / `ket-conversation-id` (body > header). Otherwise `sha256(first system|developer message canonical bytes ‖ first non-system message canonical bytes)`. Otherwise `prompt_cache_key`. Canonical bytes are the JSON re-encoding of that one message with sorted keys; this costs about 20 µs for typical first messages.
- **Eligibility (identical):** the target's `price_cache_read < price_input`, the request did not set `provider.order` (or `ket-route`), and the alias has `sticky: true`.
- **Activation (identical observable behavior):**
  - With an explicit session key, stickiness applies from the first request.
  - With the hash-derived key, stickiness applies after the first cache-hit response for that key. This is tracked in a per-node Cachex set `sticky_warm` (key → true, TTL 60 min, refreshed on use). A miss falls back to normal weighted selection. A cross-node miss only means the first request on a new node is weighted, and the pick usually agrees anyway (next bullet).
- **Placement (Ket-specific, stateless):** within the eligible tier, the sticky target is the one maximizing **weighted rendezvous hash** `-weight / ln(hash_unit(sticky_key ‖ target_id))`. Every node picks the same target with no shared state. Aggregate traffic still follows weights, and a target leaving or rejoining moves only its own share of keys.
- **Expiry:** OpenRouter expires a session after 60 min. Our placement needs no expiry; the `sticky_warm` TTL mirrors the 60 min for the activation rule.
- **`ket.auto` model pin (OD-63):** like OpenRouter's best-effort reuse of the resolved model, the alias `ket.auto` picked for a conversation is stored in the conversation state (`auto_pin`, §9.2) and reused without a new decision call for `auto_pin_ttl_min` (env setting, default 60), refreshed on each use. The pin is dropped when a hook or `setModel` override picks a model, when the pinned alias leaves the deciding set, or on TTL expiry. Pinning keeps provider+model stable, so it also keeps the prompt cache warm.
- When the sticky target is unhealthy we fall through to normal selection, and the row records `sticky=0, cache_reset_reason='sticky_unhealthy'`.

### 8.5 Cache reporting (OpenRouter-shaped)

OA-format responses get the following. Non-stream: in the body. Stream: in the final usage chunk.

```json
"usage": {
  "prompt_tokens": 194, "completion_tokens": 2, "total_tokens": 196,
  "prompt_tokens_details": {"cached_tokens": 0, "cache_write_tokens": 100, "audio_tokens": 0},
  "completion_tokens_details": {"reasoning_tokens": 0},
  "cost": 0.000123, "is_byok": true,
  "cost_details": {"upstream_inference_cost": 0.000123},
  "cache_discount": -0.000025
}
```

- `cost` is USD as a float (OpenRouter compatibility), computed from catalog prices × normalized usage, or OpenRouter's own `cost` when the target is OpenRouter.
- `is_byok` is always `true` (kept for OpenRouter-shaped clients): every connection uses the install's own provider credentials.
- `cache_discount = uncached_cost − cost`. It is negative when writes cost more than reads saved **[verify sign convention against OpenRouter responses]**.
- AN and GM responses are unchanged in the body, so native SDK types stay valid. Cost is exposed in headers `ket-cost-micros`, `ket-cache-read-tokens` and `ket-cache-write-tokens`. For streams these go in the trailing log row only, since headers are already sent; OA gets in-band usage.
- Internally everything is micros in `ai_requests`: `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`.
- Dashboard: hit rate (`cache_read / total_prompt`), savings and write overhead by alias, provider and target, plus "cache resets" counted by `cache_reset_reason` (`model_change | fallback | sticky_unhealthy | conversation_set_model | effort_change`).

### 8.6 Gemini explicit cache manager (v1)

`Ket.AI.Providers.Gemini.CacheManager`: when a request carries markers and targets a GM model with `cache_mode: explicit`:
- key = `{prv_id, model, sha256(prefix up to last marker)}` (provider+model in key, per owner rule)
- Cachex hit (TTL 4 min 30 s) → replace the prefix with `cachedContent: <name>`
- miss → create `cachedContents` (ttl 300 s) synchronously only if the prefix ≥ catalog `cache_min_tokens`, otherwise send as-is
- the TTL is not extended, matching OpenRouter's "5-minute TTL does not update"

The create call adds latency to that one request, which is the same trade OpenRouter documents.

### 8.7 Exact-match response cache (v1) **[added]**

- Eligible when `ket-cache: on` or alias `response_cache: {enabled, ttl}`, and the request has no tools with side effects (any tools → opt-in only), and no `n>1`.
- Key = `sha256(env_id ‖ prv_id ‖ upstream_model ‖ format ‖ stream? ‖ canonical(body − {user, metadata, stream_options, session_id}))`. Provider and model are in the key (owner rule). The key is computed **after** routing, so a hit is for the target routing chose. A cache keyed on the alias would silently serve another model's output after a remap.
- Storage: L1 Cachex `:ket_ai_resp` (default 256 MB on the 8 GB reference, `KET_AI_RESP_CACHE_MB`; LRU, entry ≤ 256 KB; the stored value for streams is the raw SSE bytes). Optional L2 Valkey (`KET_VALKEY_URL`) with the same key, value zstd-compressed.
- A hit replays the stored bytes. Stream hits replay SSE chunks at full speed (no artificial pacing). The row records `cache_status=hit`, `cost_micros=0`, and `saved_micros` = the original request's cost.
- Invalidation: TTL, op `ai.cache.purge` (by env, alias or key prefix), and automatic on alias-target change because the key contains the target.

### 8.8 Semantic cache (later) **[added]**

- Only on explicit opt-in per alias.
- Key space: `(env_id, prv_id, upstream_model, sha256(system + tools))` partition plus the embedding of the last user message (embedding alias `ket-embedder`).
- Store: CH table `ai_semantic_cache` with a `vector_similarity('hnsw', 'cosineDistance')` index (CH ≥ 25.8) ([CH ANN indexes](https://clickhouse.com/docs/engines/table-engines/mergetree-family/annindexes)).
- Threshold default 0.97. Lookup deadline 25 ms, after which it misses.
- Never used when the conversation has more than 1 user turn, unless the alias opts into it.

Decided
- `ket.auto` pins the model per conversation with a configurable TTL, default 60 min (OD-63, §8.4).
- Streamed response-cache hits replay at full speed. Clients that animate text pace it themselves; Ket adds no artificial delay.

Risks
- The `cache_discount` semantics are not fully documented by OpenRouter. Clients that rely on its exact sign could break. Ket documents it as `uncached − actual`.

---

## 9. Conversations

### 9.1 Identity

- Conversation key, in priority order: `ket-conversation-id` / `session_id` (explicit), then the derived sticky hash (§8.4) scoped to `(env_id, app_user_id or anonymous_id or key_id)`.
- `Ket.AI.Conversations.resolve/2` maps the key to `cnv_` (UUIDv7, minted on first sight by the shard owner).
- Messages: each proxied request is one assistant message `msg_` (client-chosen or generated) with `parent_message_id` set to the previous `msg_` in the conversation. User-turn content is not a separate entity.

### 9.2 State (owner-routed)

The shard key is `(env_id, cnv_id)`. This is a generic key for `Ket.Shard` (§22), and the ≤ 300 µs remote call is acceptable. The hot entry is ≤ 512 B:

```elixir
%Ket.AI.Conversation{id, env_id, user_id, key_hash, first_seen_ms, last_seen_ms,
  turns,                      # proxied requests count
  last_messages_length,       # messages[] length in last request
  tokens_in, tokens_out, cache_read, cost_micros,
  model_override: nil | alias_id, effort_override: nil | atom, params_override: map,
  auto_pin: nil | {alias_id, until_ms},   # ket.auto pick, §8.4; memory only (losing it costs one decision call)
  last_target: {prv_id, upstream_model} | nil, last_message_id}
```

- Request path: `Conversations.snapshot(env, key)` is a `Ket.Cluster.call` with a 5 ms deadline. On timeout the request proceeds with a "no overrides" snapshot and the row records `conv_state=timeout`. A local Cachex mirror (TTL 2 s) absorbs back-to-back requests.
- Update path: a fire-and-forget cast after the response (usage, turns, last_target).
- Persistence: the owner flushes dirty entries to `ai_conversations` in batches every 1 s, or immediately for override changes (≤ 50 ms batch window, per 01 §5.4). Counters are reconstructible from CH; overrides are not, which is why they flush fast.

### 9.3 Script semantics

| Member | Meaning |
|---|---|
| `ctx.conversation.id` | `cnv_…` |
| `ctx.conversation.length` | messages in the conversation as of this request: the request's `messages[]` length for stateless APIs (= history length), the stored cumulative count for stateful ones (`previous_response_id`) |
| `ctx.conversation.turns` | proxied requests so far in this conversation, including this one |
| `ctx.conversation.usage` | `{tokens, inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, costMicros, requests}` cumulative: up to the previous request in sync `newMessage`, including this request in `newMessage.background` |
| `ctx.conversation.model` | current alias ModelRef (after override) |
| `setModel(ref)` | durable override for **subsequent** requests (and the current one if called from the sync hook) |
| `setModelReasoningEffort(level)` | durable effort override: `ReasoningEffort` (03 §7) or `null`, clamped per target (§5.3) |
| `clearOverrides()` | **[added]** reset |

Hook timing (R-5, OD-05):
- `ai.conversation.newMessage` is **sync**: awaited when a request with a conversation is accepted, at pipeline stage 3 (§7.1), before the conversation override is read. It may pull data (KV, connectors, `fetch`) within its deadline (sync default 50 ms, max 500 ms; 400/1000 ms with `ai:["decide"]`, §7.3). Its effects apply to the **current** request and persist. On timeout or error it fails open like `initialPickModel`.
- `ai.conversation.newMessage.background` is the async variant: at-most-once (01 §8.3) after the response completes, with full usage; effects apply from the next request. It never blocks the request.
- A script may register both. The owner's example (03 §8) reads `usage.tokens` and switches models; as a sync hook the switch takes effect on the message that crosses the threshold.
- The same rule covers `ai.onResponse`: sync by default (awaited after the upstream finishes and before Ket sends the final bytes, so its tags and log-mode effects land on this row), `ai.onResponse.background` for fire-and-forget.

**Cache impact.** `setModel` changes provider+model, so the provider prompt cache for that conversation is lost (owner's rule). The adapter records `cache_reset_reason='conversation_set_model'` on the next request. The dashboard shows "estimated cache cost of overrides" = `Σ(cache_read tokens of previous turn × (price_input − price_cache_read))`. Effort changes on Anthropic invalidate the messages cache when sent as a top-level parameter. For catalog models with `mid_conversation_effort: true`, the AN adapter instead appends the per-message effort system message (`role:"system", content: [], output_config:{effort}`; beta `mid-conversation-output-config-2026-07-01`), which avoids the reset **[verify availability per model at build time]**.

Decided
- `newMessage` is sync; `newMessage.background` is async (OD-05, R-5). A sync `newMessage` puts the script on the hot path of every message in the conversation; the deploy diff shows its p99 next to TTFT.

Risks
- Derived conversation keys can merge two unrelated conversations that share the same first system and first user message, for example "Hi" with the same system prompt. Mitigation: derived keys are scoped by user, and docs strongly recommend `ket-conversation-id`.

---

## 10. Spending, budgets, rate limits, virtual keys

### 10.1 Counters

- Scopes: `env`, `key`, `user` (app user), `alias`, `conversation` (in §9 state).
- Windows: current UTC day and current UTC month. Rolling 1 min is used for tpm/rpm.
- Each value is `{requests, tokens, cost_micros}`.
- Per-node deltas live in ETS `:ket_ai_spend` (`update_counter`).
- **env/key/alias:** every 1 s each `ai` node broadcasts its non-zero deltas on PubSub `ai_spend:<env_id>`. Receivers add them to a `remote` column. Total = local + Σ remote.
  - At boot or period rollover the base comes from CH `ai_spend_daily` (sum for the period), queried once per env lazily.
  - Error is bounded by 1 s of cluster spend plus lost broadcasts. Anti-entropy reloads from CH every 5 min.
- **user:** user counters live in the `Ket.Shard` owner of `(env_id, user_id)`. Proxy nodes send deltas as a batched cast every 1 s. Reads use a local Cachex mirror (TTL 1 s, refreshed asynchronously on access), so the budget check never waits on the network.
- **Script view (OD-04):** `ctx.spending` is always the **environment** (`{day, month}` windows of `{requests, tokens, costMicros}`). Per-user spend lives under the user: `ctx.user.spending` (same shape; absent when `ctx.user` is null). Key and alias spend are not on ctx; they come from Op `ai.spend.query`. The app API reads the same numbers with Op `ai.spend.current` (`env`, or `user_id` for one user).

### 10.2 Budgets **[added]**

`ai_budgets` rows hold:
- `scope` (env|key|user|alias|cohort) and `scope_id` (null = every user)
- `period` (day|month)
- `limit_cost_micros` / `limit_tokens`
- `action`: `block` (402 `budget_exceeded`) | `downgrade:<alias>` (route rewrite) | `notify`
- `alert_thresholds` [50, 80, 100], delivered through Alerts/Webhooks (§22)

The check is `Ket.AI.Budgets.check/2` (≤ 10 µs): all applicable budgets are precompiled per env in the snapshot.

Modes:
- `soft` (default): check the current total < limit before the request. Overshoot ≤ in-flight requests' cost + 1 s.
- `strict` (per key): reserve `est_input × price_input + max_tokens × price_output` atomically (`update_counter` with a threshold) on the **local** node share (limit ÷ `ai` node count, rebalanced every 10 s from gossip), then release the difference at the end.

### 10.3 Rate limits

- `rpm`, `tpm` (input estimate at admission, corrected after) and `concurrency` per key, user or env.
- Token bucket in ETS per node with limit ÷ node count (01 §7.4). It is global via Valkey (`GCRA` Lua script, one round trip, ~0.3 ms) when `KET_VALKEY_URL` is set and the env opts in.
- Concurrency: an ETS counter incremented on admission and decremented in an `after` block. A crashed request process is covered by a monitor in `Ket.AI.Budgets.Concurrency`, which owns a `{pid, key}` ETS bag.
- Rejection: `429 rate_limited` with `retry-after` and `ratelimit-*` headers.

### 10.4 Virtual keys

`ket_vk_` (01 §4.3) with `ai_virtual_key_settings`:
- `allowed_aliases`, `allow_raw_models=false` (when true, the key may also use models with direct access on, §2.2)
- `budget_id`, `rate_limits`
- `allowed_origins` (for browser use, enables CORS on `/ai/*`)
- `require_user_token` (default true when origins are set), `bound_user_id` (optional)

For client-side use the browser sends `ket-user-token` (§2.2), minted by the customer backend through `@ket/js` server helper `ket.ai.mintUserToken(userId, {ttl})`.

Decided
- `ctx.spending` = environment; `ctx.user.spending` = that user (OD-04). The owner's `ctx.spending.month.tokens > ctx.config.tokenSpendingWarn` is therefore an environment-wide guard.
- Budget enforcement ships in v1 with the counters (OD-56).

Risks
- Soft budgets overshoot under burst concurrency, for example 500 concurrent long generations. Strict mode exists, and docs must state the bound.

---

## 11. Provider credentials

- Every connection uses the install's own provider credentials (there are no Ket-managed or resold keys, R-1; OD-58 moot). A connection is an `ai_provider_connections` row with an encrypted credential (`Ket.Vault` keyring, env-var default or KMS/Vault, OD-25; 01 §13). The credential is write-only through the API; `secrets:reveal` does not apply. Op `ai.providers.test` makes a cheap call (models list) and returns status and latency only.
- Scope: `env_id` set → that environment only (keeps staging and production keys apart); `env_id NULL` → shared by every environment of the org.
- Precedence: alias targets name an explicit `prv_` id, so there is no implicit precedence. `provider/model` direct access uses the env connection of that kind first, then the org-wide one.

Risks
- One shared provider key across environments means staging traffic counts against production's provider rate limits. Mitigation: env-level connections for production, and the dashboard warns when production uses an org-wide connection.

---

## 12. Logging, PII redaction, opt-out, retention

### 12.1 Levels

Levels: `none` (only counters) | `metadata` (the row, no bodies) | `full` (row + redacted bodies). Resolution per request (OD-55), later steps override earlier ones:
1. Env setting `ai_log_level`, set by an admin (`ai:admin`). Out of the box `metadata`, a privacy-first choice.
2. Per request: a script effect `ai.set_log_mode` (`ctx.logMode("full")` in any sync AI hook that runs before the row is emitted: `initialPickModel`, `newMessage`, `beforeSend`, `onResponse`), or the `ket-log` header (§2.2: raise or lower from `sk`, lower only from `vk`). If both are present the script wins, because it runs after the header is read. Raising to `full` after streaming has started still works: the capture buffer (§3.3, spilled to the spool file past 256 KB) is kept at every level until the row is emitted, then discarded unless the level is `full`.
3. End-user opt-out caps the result at `metadata` and nothing overrides it:
   - user property `$ai_logging_opt_out = true`
   - the Compliance consent state for purpose `ai_logging` is denied (§22)

`ai_requests.log_level` records the effective level and `log_level_source` (`env | script | header | opt_out`).

### 12.2 Bodies

- Captured in the request process: the request is the raw bytes; the response is the capture buffer (§3.3) or the full non-stream body. `Ket.AI.Observe.BodyWriter` (pool of 4 per node, bounded mailbox, shed with counter `ket_ai_body_dropped_total`) redacts, compresses (zstd level 3), and writes:
  - ≤ 64 KB per side → CH `ai_bodies` row via the WAL
  - larger → `Ket.Storage` key `org/prj/env/ai-bodies/yyyy/mm/air_….zst`, with the ref in the row
- Raw SSE is stored as-is. The dashboard reconstructs text, tool calls and reasoning with the same `Translate.Stream` decoder (Op `ai.requests.get_body`). With `pii:read` the stored (redacted) body is returned; without it every string value is masked to `[MASKED n chars]` while structure, roles, tool names and lengths stay visible (OD-26).

### 12.3 Redaction (`Ket.AI.Redact`)

Detectors run on JSON string values only. The redactor walks the decoded map; for SSE it decodes events at write time, off the hot path.

| Detector | Method |
|---|---|
| email | regex |
| phone | E.164-ish regex with ≥ 9 digits |
| credit card | regex + Luhn |
| IBAN | regex + mod-97 |
| US SSN | regex with area rules |
| IPv4/IPv6 | regex |
| secrets | `sk-…`, `ghp_…`, `AKIA…`, JWT `eyJ…\.…\.…`, `ket_(sk\|vk\|pat\|sat)_` with CRC check |
| custom | per-env regex list (RE2-safe subset; compiled once, timeout guarded by input size ≤ 1 MB per value) |

- Replacement: `[EMAIL_1]`, `[CARD_1]`… stable within one request/response pair.
- Redaction applies to **stored** bodies. Upstream redaction (sending redacted prompts to the provider) is a guardrail action (§14).
- Retention: env `ai_body_retention_days` (default 30) via the CH TTL on `ai_bodies` and an object-storage lifecycle job. Metadata rows follow env `retention_days`.
- DSR: `Ket.Compliance` deletes by `user_id` using `ALTER TABLE … DELETE` / lightweight delete on `ai_requests`, `ai_bodies` and `ai_satisfaction_estimates`, deletes object keys listed in the rows, and deletes `ai_conversations` rows.

Decided
- Default `metadata`, admin-configurable per env, overridable per request from scripts (`ctx.logMode`) and `sk` callers (OD-55).

Risks
- Regex PII detection has false negatives (names, addresses). Docs must not claim completeness. NER/LLM detection is later.

---

## 13. User message satisfaction estimation

Goal: for each assistant message `msg_`, predict the feedback the user would give (positive or negative, and a 1–5 rating) **before** they give any. The prediction updates as interaction signals arrive, and quality is measured against explicit feedback.

### 13.1 Signals

| Signal | Source | Event / field | Polarity prior |
|---|---|---|---|
| thumbs up/down, rating 1–5, comment | SDK | `$ai_interaction{signal:"thumbs", value:"up"\|"down"}`, `{signal:"rating", value:4}` | label (never a feature) |
| copy response (or part) | SDK `copy` DOM event within message element | `signal:"copy", chars` | + |
| share / export | SDK | `signal:"share"` | + |
| regenerate | SDK, or server (same conversation, new request whose `messages[]` equals previous minus last assistant) | `signal:"regenerate"` | − |
| edit previous prompt and resend | SDK, or server (prefix diverges at last user message) | `signal:"edit"` | − |
| stop button / stream aborted by client | server (`client_aborted`) + SDK `signal:"stop"` | — | − |
| abandon: page hidden/unmounted within N s of stream end without further action | SDK (`visibilitychange`, unmount) | `signal:"abandon", ms_after_end` | − (weak) |
| dwell: visible time of message (IntersectionObserver ≥ 50 %) | SDK | `signal:"dwell", ms` | + if ≈ reading time |
| time to next user message | server (next request in conversation) | feature | short + negative follow-up → − |
| follow-up similarity: next user message ≈ previous user message (trigram Jaccard ≥ 0.6) → rephrase | server | feature | − |
| follow-up lexical negativity ("no", "wrong", "that's not", "doesn't work", "still", locale lists) | server (cheap lexicon) | feature | − |
| follow-up gratitude ("thanks", "perfect", "great") | server | feature | + |
| conversation ends after this message (no next message within 30 min, session ended) | server job | feature | context-dependent |
| finish_reason `length` / `content_filter`, tool error, guardrail hit | server | feature | − |
| TTFT, total latency vs alias p50 | server | feature | − when slow |
| LLM judge score (sampled) | async job | feature + weak label | ± |

### 13.2 SDK capture

`@ket/js` `ai` submodule is lazy-loaded, ≤ 2 KB gz, and outside the 12 KB core budget:

```ts nocheck browser SDK usage fragment (ket, element undeclared)
// Message id comes from the proxy response header `ket-message-id`, or the app mints it and sends it as `ket-message-id`.
const m = ket.ai.message({ messageId, conversationId });
m.streamStarted(); m.streamEnded();
m.copied({ chars: 120 }); m.regenerated(); m.edited(); m.stopped(); m.shared();
m.thumbs("down", { comment: "wrong API" }); m.rate(4);
// automatic: dwell + abandon + copy capture bound to a DOM element
const dispose = m.observe(element);
```

`@ket/react`: `useAIMessage({ messageId, conversationId })` returns `{ ref, thumbs, rate, regenerated, edited, stopped }`. The `ref` attaches copy, visibility and unmount observers. Signals are ordinary events through ingest (packed format, batched, `sendBeacon` on unload). Events: `$ai_interaction` with props `$ai_message_id`, `$ai_conversation_id`, `signal`, `value`, `ms`.

Prefilled feedback **[added]**: `<AIFeedback messageId prediction={…} />` (in `@ket/react`) pre-selects the predicted rating. Estimates are readable with a secret key only (OD-60), never with `pk`/`vk`, so the app's backend fetches the estimate (Op `ai.satisfaction.get_estimates`, REST with `sk`) and passes `{predictedRating, confidence}` to the widget. Copy is shown as a question ("Was this not helpful?"), never as a recorded answer.

### 13.3 Estimator

Module `Ket.AI.Satisfaction`. Jobs run in the Oban queue `ai_async`.

1. **Provisional estimate** when the response completes, from server features only (finish reason, latency, guardrail, abort). It is computed in-process at row emit (≤ 50 µs, a pure function) and stored with `stage = 'provisional'`.
2. **Window close** happens at the first of: the next user message in the conversation (server sees the next request), 10 min after stream end, or the session-end event. Then `Ket.AI.Satisfaction.Jobs.Estimate` (unique per `msg_`) gathers:
   - SDK signals for `msg_` from CH `events`, which needs ingest-to-queryable p99 5 s, so the job is scheduled with a +10 s delay
   - follow-up features from the next request (its last user message comes from the body if logged; if bodies are not logged, the features are computed **on the request path** of the next request — trigram Jaccard on ≤ 4 KB, ≤ 100 µs — and stored as numbers only in the row column `followup_features`)
   - the LLM judge result if sampled
   It writes `stage = 'final'`.
3. **Late updates**: signals arriving after final, such as a late copy, trigger a re-estimate (`stage='updated'`), capped at 3 per message.

Models (all v1, OD-12):
- **Heuristic** (built first; the fallback while a project has too few labels): logistic function over hand-set weights from §13.1 priors, documented in the docs and versioned `heuristic-1`.
- **Learned per project**: L2-regularized logistic regression with `Scholar.Linear.LogisticRegression` (elixir-nx/scholar) **[verify current API]**. Training data: messages with an explicit thumbs or rating label in the last 90 days. Label features are excluded from inputs. It trains when there are ≥ 500 labels with ≥ 50 per class, otherwise the project uses the heuristic. Nightly `Jobs.Train` runs; a model version `stm_` is stored in `ai_satisfaction_models` (coefficients JSON ≤ 4 KB). Inference is a dot product (≤ 5 µs).
- **LLM judge (opt-in, OD-60)** at sample rate `judge_sample` (default 0; an admin turns it on per env, Op `ai.satisfaction.settings`). It sends end-user content to another model, so it is off until enabled. Alias `ket.judge` receives (last user message, assistant output, next user message) and returns `{satisfaction: 1..5, reasons[]}` as structured output. Bodies are required; when the log level forbids bodies the judge is disabled. The result is a feature and also a weak label (weight 0.3).

Output (`ai_satisfaction_estimates`): `score` (P(positive) 0–1), `predicted_rating` (1–5, calibrated via isotonic mapping fitted on labelled data, else `round(1 + 4×score)`), `confidence` (0–1 = 1 − normalized entropy × coverage of signals), `top_factors` (top 3 feature contributions), `model_version`, `stage`.

Feedback integration: when `stage='final'` and `confidence ≥ env threshold (0.7)`, call `Ket.Feedback.upsert_estimated/2`, which creates or updates `fbk_` with `source='estimated'`, linked to `msg_`. Explicit feedback later sets `fbk_.source='explicit'` and keeps the estimate for evaluation.

### 13.4 Evaluation of the estimator

- Nightly `Jobs.Evaluate` per project, on a time-based holdout of the last 14 days of labelled messages not used in training. It computes AUC-ROC, Brier score, ECE (10 bins), Spearman ρ (rating vs predicted rating), coverage (share of messages with confidence ≥ threshold) and precision of "negative" flags at the threshold.
- Gate: a new model version is promoted only if AUC ≥ previous − 0.01 and ECE ≤ 0.05; otherwise the previous version stays and the dashboard shows why.
- The dashboard "Estimator quality" shows a calibration plot, AUC over time, and label volume.

### 13.5 Dashboards

- Satisfaction by alias, model, provider, client and cohort over time.
- Distribution of predicted ratings.
- Worst conversations, linked to request detail.
- Signal funnel: copy, regenerate and abandon rates.
- Satisfaction as an **experiment metric**, so model A/B via flags gets quality and not only cost (§22).

Decided
- The LLM judge is opt-in; estimate reads need a secret key (or a dashboard member with `ai:read`) and are never served to `pk`/`vk` keys (OD-60).
- Capture, heuristic, prefilled widget and learned model are all v1 (OD-12).

Risks
- Labels are sparse and biased (only unhappy or very happy users click thumbs). Mitigation: calibrate on labelled data and report coverage. The estimator is a ranking signal, not ground truth.

---

## 14. Guardrails **[added]**

- `ai_guardrails` (env, ordered, `grd_`): `stage` pre|post, `check`, `action`, `applies_to` (aliases, keys).
- Checks:
  - `pii` (§12.3 detectors)
  - `regex_deny`
  - `max_input_tokens`
  - `max_cost_micros` (pre: estimate)
  - `json_schema` (post, non-stream only)
  - `moderation` (later: provider moderation endpoint or `ket-guard` alias)
  - `prompt_injection_heuristic` (later)
- Actions: `block` (400 `guardrail_blocked`), `redact` (pre: rewrite request strings with placeholders, re-hydrated in non-stream responses), `flag` (row tag), `route:<alias>`.
- Streaming post-checks cannot block bytes already sent. Options per guardrail are `flag` (async, after stream) or `buffered` (holds the whole response; streams become non-streaming to the client, documented cost).
- Budget: pre-checks with regex ≤ 0.5 ms per 32 KB (§19). Model-based checks add that model's latency and are always explicit.

Decided
- Custom guardrails are scripts: `ai.onRequest.beforeSend` with the `ai.block` effect (03 §6.2) already covers pre-checks, and `ai.onResponse` with `ai.tag` covers `flag`-style post-checks. No separate guardrail hook.

Risks
- Guardrails sold as "safety" create liability. Docs position them as policy tooling.

---

## 15. Prompt management, playground, evals **[added]**

### 15.1 Prompts (v1, OD-14)

- `prm_` (project) with versions `pmv_` (immutable).
- A version holds: template messages (mustache `{{var}}`), variables schema, alias + params, `cache_breakpoints` (explicit markers placed by the editor).
- Labels per env: `production`, `staging`, custom. Moving a label is an Op with audit and rollback, mirroring script deployments.
- Use:
  - `model: "ket/prompt:<slug>@<label>"` with body `{"ket_prompt_variables": {...}, "messages": [extra turns]}`
  - or SDK `ket.ai.prompts.get(slug, {label})` (cached compiled template, ETag) and render client-side
  - or Op `ai.prompts.render` (REST with `sk`) to get the rendered messages without calling a model
- Rendering is in-process (≤ 50 µs). Variables go after the last breakpoint (§8.2).

### 15.2 Playground (v1, OD-14)

- Dashboard page that calls Op `ai.playground.run` (actor = member; the same Op is callable over REST with `sk`, returning SSE, R-3). The Op calls `Ket.AI.Proxy.internal_call/3` with streaming over a Phoenix Channel `ai_playground:<run_id>`.
- Compares 1–4 targets side by side and shows cost, latency and cache usage.
- "Replay" loads a logged request (needs `pii:read` if it has bodies; masked bodies cannot be replayed). "Save as prompt version" and "Add to dataset" are available.
- Playground calls are rows with `origin='ket_feature', purpose='playground'` and count toward the env's spend and budgets.

### 15.3 Evals (later)

- Datasets `dst_` (items: input messages, expected output, metadata; import from logged requests, CSV, JSONL).
- Evaluators: `exact`, `regex`, `json_schema`, `contains`, `llm_judge` (rubric, alias `ket.judge`), `script` (hook `ai.eval.score`, run on the test workerd pool so evals never load production).
- Runs `evr_` via Oban `ai_async` (concurrency per env 4). Results go to CH `ai_eval_results`.
- Online evals: a sampled share of production rows scored by evaluators asynchronously.
- An agent can run "evaluate prompt v3 vs v2 on dataset X" through Ops.

Decided
- Prompts and playground are v1 (OD-14). Evals stay later.

Risks
- Feature sprawl. Evals stay "later" unless the owner promotes them.

---

## 16. Script API for AI (requested additions to `packages/script-types`)

The only script-API declaration is 03 §7 (`@ket/script-types`). This plan publishes no TypeScript of its own. Everything this plan needs has been merged there; this list records what was requested and where it landed, so reviewers can check the merge:

| Requested | Landed in 03 §7 as |
|---|---|
| `ReasoningEffort` incl. `xhigh`, `max` | `none \| minimal \| low \| medium \| high \| xhigh \| max`; per-target clamping in the §5.3 parameter support matrix |
| `forDeciding()` returning a formatted set | `DecidingSet { models, format() }`; only aliases with `usageDescription` |
| `ModelRef.usageDescription`, interned refs | `ModelRef` (interned per invocation; `alias` null for raw models) |
| Fallback chain from `initialPickModel` | `ModelPick` accepts an array (tried in order, §7.7) |
| `Usage.cacheReadTokens` | `Usage { cacheReadTokens, cacheWriteTokens, … }` |
| Spending scope (OD-04) | `ctx.spending: Spending { day, month }` = environment; `ctx.user.spending: Spending` = that user. **Change requested in 03 §7:** drop `scope`, `env` and `key` from `Spending` |
| `Conversation.id = cnv_…`, `turns`, `reasoningEffort`, `clearOverrides()` | as requested, plus `externalId` (app-supplied id); `length` per §9.3 |
| `setModelReasoningEffort` (owner spelling) | canonical name |
| `setParams`, `tag` on the initialPickModel ctx | on `AiRequestContext` (effects `ai.set_params`, `ai.tag`) |
| `needs: ["messages"]` | `HookOptions.needs` |
| `phase: "before"` for `newMessage` | superseded by R-5: `ai.conversation.newMessage` is sync, `ai.conversation.newMessage.background` is async. **Change requested in 03 §6.2/§7:** remove `mode: "sync"`, add the `.background` slots |
| `ctx.logMode(level)` (OD-55) | **requested:** method on `AiRequestContext` and `ConversationContext`, effect `ai.set_log_mode` |
| `ctx.setAbortBehavior("cancel" \| "drain")` (OD-61) | **requested:** method on `AiRequestContext` and `ConversationContext`, effect `ai.set_abort_behavior` |
| `ctx.user.properties` | named `ctx.user.props` (03 is authoritative) |
| error `unknown_model` | `KetError.code "unknown_model"` |
| `ai.onResponse.completed` | hook `ai.onResponse` (sync, R-5) + `ai.onResponse.background` (async) |
| hook `ai.eval.score` | `ai.eval.score` (later) |
| smartDecide `deadlineMs` | `timeoutMs`; resolves `undefined` on timeout everywhere (= keep requested model) |
| smartDecide `classify` `options` | `labels`; `boolean` mode also exists |

Effects this plan applies (`Ket.AI.Hooks.apply_effects/2`), in the wire shape `{"t":"<family>.<snake_verb>","v":…}` (03 §7 effect table): `ai.set_params`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`, `ai.set_messages`, `ai.add_fallback`, `ai.block`, `ai.conversation.set_model`, `ai.conversation.set_model_reasoning_effort`, `ai.conversation.set_metadata`, `ai.conversation.clear_overrides`. The routing choice is the hook's `result` (`{"model":"mdl_…"}` or `{"chain":[…]}`), not an effect.

The owner's examples in the final API, with their CI fixtures, are in 03 §8 (single copy).

Every script capability above has an app-API equivalent (R-3): routing choice → `model` field or a routing rule; `setParams` → request body; `logMode` → `ket-log`; `setAbortBehavior` → `ket-on-client-abort`; conversation effects → `ai.conversations.set_override/clear_override`; `smartDecide` → `ai.decide.run`; spending → `ai.spend.current` (§18.1).

Decided
- Owner example 1: **newer** users (created within the last day) get the smarter model; the comparison is `>` (OD-02, fixed in 03 §8).

Risks
- Interned `ModelRef` identity only holds within one invocation. Comparing refs across awaits of different invocations is meaningless, and docs must say so.

---

## 17. Data model

### 17.1 App DB (adapter-neutral per 01 §5.3; Postgres shown)

```sql
CREATE TABLE ai_provider_connections (
  id              uuid PRIMARY KEY,                    -- prv_
  org_id          uuid NOT NULL REFERENCES orgs(id),
  env_id          uuid REFERENCES environments(id),    -- NULL = shared by every env of the org
  kind            text NOT NULL CHECK (kind IN ('openrouter','anthropic','gemini','openai_compat','bedrock','vertex','azure')),
  name            text NOT NULL,
  base_url        text,
  credential_enc  bytea NOT NULL,                      -- Ket.Vault envelope
  credential_kid  text NOT NULL,
  settings        jsonb NOT NULL DEFAULT '{}',         -- region, api_version, extra headers, supports_responses, h2_ok, zdr
  disabled_at     timestamp(6),
  inserted_at     timestamp(6) NOT NULL,
  updated_at      timestamp(6) NOT NULL,
  deleted_at      timestamp(6)
);
CREATE INDEX ai_provider_connections_env ON ai_provider_connections (env_id);

CREATE TABLE ai_model_aliases (
  id                uuid PRIMARY KEY,                  -- mdl_
  project_id        uuid NOT NULL REFERENCES projects(id),
  slug              text NOT NULL,
  description       text,
  usage_description text,                              -- ≤ 500 chars, for forDeciding()
  requires          jsonb NOT NULL DEFAULT '[]',
  default_params    jsonb NOT NULL DEFAULT '{}',
  tags              jsonb NOT NULL DEFAULT '[]',
  inserted_at       timestamp(6) NOT NULL,
  updated_at        timestamp(6) NOT NULL,
  deleted_at        timestamp(6),
  UNIQUE (project_id, slug)
);

CREATE TABLE ai_alias_env_mappings (
  alias_id          uuid NOT NULL REFERENCES ai_model_aliases(id),
  env_id            uuid NOT NULL REFERENCES environments(id),
  targets           jsonb NOT NULL,                    -- [{prv_id, upstream_model, weight, priority, params_override, max_rpm}]
  strategy          text NOT NULL DEFAULT 'priority_weighted',
  retry             jsonb NOT NULL DEFAULT '{}',
  total_timeout_ms  integer NOT NULL DEFAULT 600000,
  sticky            boolean NOT NULL DEFAULT true,
  response_cache    jsonb NOT NULL DEFAULT '{"enabled":false}',
  on_client_abort   jsonb NOT NULL DEFAULT '"cancel"',  -- "cancel" | "drain" | {"when": "<KEX>"}, §3.6
  updated_at        timestamp(6) NOT NULL,
  PRIMARY KEY (alias_id, env_id)
);

CREATE TABLE ai_direct_models (                         -- per-model direct access toggle, OD-57
  env_id          uuid NOT NULL REFERENCES environments(id),
  provider_kind   text NOT NULL,
  upstream_model  text NOT NULL,
  on_client_abort jsonb NOT NULL DEFAULT '"cancel"',
  updated_at      timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, provider_kind, upstream_model)    -- row present = direct access on
);

CREATE TABLE ai_routing_rules (
  id          uuid PRIMARY KEY,                        -- rtr_
  env_id      uuid NOT NULL REFERENCES environments(id),
  position    integer NOT NULL,
  name        text NOT NULL,
  when_expr   text NOT NULL,                           -- KEX
  action      jsonb NOT NULL,                          -- {route|params|deny}
  enabled     boolean NOT NULL DEFAULT true,
  inserted_at timestamp(6) NOT NULL,
  updated_at  timestamp(6) NOT NULL
);
CREATE INDEX ai_routing_rules_env ON ai_routing_rules (env_id, position);

CREATE TABLE ai_budgets (
  id                 uuid PRIMARY KEY,                 -- bdg_
  env_id             uuid NOT NULL REFERENCES environments(id),
  scope              text NOT NULL CHECK (scope IN ('env','key','user','alias','cohort')),
  scope_id           text,                             -- prefixed id or NULL (= every user)
  period             text NOT NULL CHECK (period IN ('day','month')),
  limit_cost_micros  bigint,
  limit_tokens       bigint,
  action             text NOT NULL,                    -- 'block' | 'notify' | 'downgrade:<alias_id>'
  mode               text NOT NULL DEFAULT 'soft' CHECK (mode IN ('soft','strict')),
  alert_thresholds   jsonb NOT NULL DEFAULT '[50,80,100]',
  inserted_at        timestamp(6) NOT NULL,
  updated_at         timestamp(6) NOT NULL
);

CREATE TABLE ai_rate_limits (
  id          uuid PRIMARY KEY,
  env_id      uuid NOT NULL REFERENCES environments(id),
  scope       text NOT NULL CHECK (scope IN ('env','key','user')),
  scope_id    text,
  rpm         integer, tpm integer, concurrency integer,
  global      boolean NOT NULL DEFAULT false,         -- use Valkey if available
  inserted_at timestamp(6) NOT NULL,
  updated_at  timestamp(6) NOT NULL
);

CREATE TABLE ai_virtual_key_settings (
  key_id            uuid PRIMARY KEY REFERENCES api_keys(id),
  allowed_aliases   jsonb NOT NULL DEFAULT '[]',
  allow_raw_models  boolean NOT NULL DEFAULT false,
  budget_id         uuid REFERENCES ai_budgets(id),
  allowed_origins   jsonb NOT NULL DEFAULT '[]',
  require_user_token boolean NOT NULL DEFAULT true,
  bound_user_id     text,
  updated_at        timestamp(6) NOT NULL
);

CREATE TABLE ai_conversations (
  id               uuid PRIMARY KEY,                   -- cnv_
  env_id           uuid NOT NULL REFERENCES environments(id),
  key_hash         bytea NOT NULL,                     -- sha256 of conversation key
  user_id          uuid,
  model_override   uuid,                               -- mdl_
  effort_override  text,
  params_override  jsonb NOT NULL DEFAULT '{}',
  turns            integer NOT NULL DEFAULT 0,
  cost_micros      bigint NOT NULL DEFAULT 0,
  first_seen_at    timestamp(6) NOT NULL,
  last_seen_at     timestamp(6) NOT NULL,
  UNIQUE (env_id, key_hash)
);

CREATE TABLE ai_catalog_overrides (
  org_id        uuid NOT NULL REFERENCES orgs(id),
  provider_kind text NOT NULL,
  upstream_model text NOT NULL,
  data          jsonb NOT NULL,                        -- price/capability overrides
  updated_at    timestamp(6) NOT NULL,
  PRIMARY KEY (org_id, provider_kind, upstream_model)
);

CREATE TABLE ai_guardrails (                           -- v1
  id uuid PRIMARY KEY, env_id uuid NOT NULL REFERENCES environments(id),   -- grd_
  position integer NOT NULL, stage text NOT NULL CHECK (stage IN ('pre','post')),
  check_kind text NOT NULL, config jsonb NOT NULL, action text NOT NULL,
  applies_to jsonb NOT NULL DEFAULT '{}', enabled boolean NOT NULL DEFAULT true,
  inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL
);

CREATE TABLE ai_prompts (id uuid PRIMARY KEY, project_id uuid NOT NULL REFERENCES projects(id),   -- prm_
  slug text NOT NULL, description text, inserted_at timestamp(6) NOT NULL, updated_at timestamp(6) NOT NULL,
  deleted_at timestamp(6), UNIQUE (project_id, slug));
CREATE TABLE ai_prompt_versions (id uuid PRIMARY KEY, prompt_id uuid NOT NULL REFERENCES ai_prompts(id),  -- pmv_
  number integer NOT NULL, template jsonb NOT NULL, variables_schema jsonb NOT NULL DEFAULT '{}',
  alias_id uuid, params jsonb NOT NULL DEFAULT '{}', created_by text NOT NULL, inserted_at timestamp(6) NOT NULL,
  UNIQUE (prompt_id, number));
CREATE TABLE ai_prompt_labels (prompt_id uuid NOT NULL REFERENCES ai_prompts(id), env_id uuid NOT NULL REFERENCES environments(id),
  label text NOT NULL, version_id uuid NOT NULL REFERENCES ai_prompt_versions(id), updated_at timestamp(6) NOT NULL,
  PRIMARY KEY (prompt_id, env_id, label));

CREATE TABLE ai_satisfaction_models (id uuid PRIMARY KEY, project_id uuid NOT NULL REFERENCES projects(id),  -- stm_
  kind text NOT NULL, coefficients jsonb NOT NULL, metrics jsonb NOT NULL, promoted boolean NOT NULL DEFAULT false,
  inserted_at timestamp(6) NOT NULL);
```

Env-level AI settings live in the env settings document (01 §5): `ai_log_level` (default `metadata`), `ai_body_retention_days` (30), `auto_pin_ttl_min` (60), `ai_drain_max_ms` (300 000), `ai_keepalive_ms`, `ai_client_stall_ms`, `judge_sample` (0).

Every mutation of these tables and settings (except `ai_conversations` counters) bumps `environments.config_version` and broadcasts `cfg:<env_id>` (01 §5.5). It is compiled into snapshot kind `:ai`.

### 17.2 ClickHouse (`priv/ch/migrations/00NN_ai.sql`)

```sql
CREATE TABLE IF NOT EXISTS ket.ai_requests {on_cluster}
(
  env_id               UUID,
  ts                   DateTime64(3, 'UTC'),            -- request received
  request_id           UUID,                            -- air_
  parent_request_id    Nullable(UUID),                  -- decision/judge calls
  origin               LowCardinality(String),          -- 'app'|'ket_agent'|'ket_feature'; customer dashboards filter origin='app' by default
  purpose              LowCardinality(String),          -- sub-field: app→'' ; ket_feature→'decision'|'judge'|'playground'|'eval'|'guardrail'|'digest'; ket_agent→'smart'|'fast' (OD-66, 07)
  conversation_id      Nullable(UUID),
  message_id           UUID,
  user_id              Nullable(UUID),
  app_user_id          String,
  client_id            Nullable(UUID),
  key_id               UUID,
  ingress_format       LowCardinality(String),
  egress_format        LowCardinality(String),
  translated           UInt8,
  requested_model      LowCardinality(String),
  alias_id             Nullable(UUID),
  provider_conn_id     UUID,
  provider_kind        LowCardinality(String),
  upstream_model       LowCardinality(String),
  route_reason         LowCardinality(String),
  route_trace          String CODEC(ZSTD(3)),           -- JSON
  hook_status          LowCardinality(String),          -- none|ok|timeout|error|breaker_open
  hook_ms              Float32,
  status               LowCardinality(String),          -- ok|error|client_aborted|upstream_aborted|blocked
  abort_action         LowCardinality(String),          -- ''|cancel|drain|drain_cut (§3.6)
  error_code           LowCardinality(String),
  http_status          UInt16,
  stream               UInt8,
  finish_reason        LowCardinality(String),
  ttft_ms              Float32,
  latency_ms           Float32,
  upstream_ms          Float32,
  ket_overhead_us      UInt32,
  attempts             Nested(prv UUID, model LowCardinality(String), http_status UInt16, error LowCardinality(String), ms Float32),
  tokens_input         UInt32,                          -- uncached remainder
  tokens_output        UInt32,
  tokens_cache_read    UInt32,
  tokens_cache_write_5m  UInt32,
  tokens_cache_write_1h  UInt32,
  tokens_cache_write_30m UInt32,
  tokens_cache_write_12h UInt32,
  tokens_reasoning     UInt32,
  usage_estimated      UInt8,
  cost_micros          UInt64,
  uncached_cost_micros UInt64,
  upstream_cost_micros Nullable(UInt64),
  sticky               UInt8,
  cache_reset_reason   LowCardinality(String),
  resp_cache_status    LowCardinality(String),          -- none|hit|miss|bypass|semantic_hit
  saved_micros         UInt64,
  messages_length      UInt16,
  has_tools            UInt8,
  has_images           UInt8,
  followup_features    Map(LowCardinality(String), Float32),   -- similarity, negativity, gap_ms of THIS request vs previous message
  guardrail_flags      Array(LowCardinality(String)),
  properties           Map(LowCardinality(String), String),
  trace_id             String,
  log_level            LowCardinality(String),
  log_level_source     LowCardinality(String),          -- env|script|header|opt_out (§12.1)
  body_ref             String,                          -- '' | 'ch' | storage key
  retention_days       UInt16
)
ENGINE = {engine}
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), provider_kind, upstream_model, ts, request_id)
TTL toDateTime(ts) + toIntervalDay(retention_days);

CREATE TABLE IF NOT EXISTS ket.ai_bodies {on_cluster}
( env_id UUID, ts DateTime64(3,'UTC'), request_id UUID, user_id Nullable(UUID),
  request String CODEC(ZSTD(3)), response String CODEC(ZSTD(3)),   -- zstd payloads already redacted
  response_kind LowCardinality(String),                             -- 'json'|'sse'
  redactions Map(LowCardinality(String), UInt16), body_retention_days UInt16 )
ENGINE = {engine} PARTITION BY toYYYYMM(ts) ORDER BY (env_id, request_id)
TTL toDateTime(ts) + toIntervalDay(body_retention_days);

CREATE TABLE IF NOT EXISTS ket.ai_requests_inflight {on_cluster}   -- crash accounting, §20
( env_id UUID, ts DateTime64(3,'UTC'), request_id UUID, node LowCardinality(String),
  provider_conn_id UUID, upstream_model LowCardinality(String), key_id UUID, user_id Nullable(UUID),
  est_input_tokens UInt32, phase LowCardinality(String) )            -- 'start'|'end'
ENGINE = {engine} PARTITION BY toDate(ts) ORDER BY (env_id, request_id, phase) TTL toDateTime(ts) + INTERVAL 2 DAY;

CREATE TABLE IF NOT EXISTS ket.ai_spend_daily {on_cluster}
( env_id UUID, day Date, key_id UUID, user_id UUID, alias_id UUID,      -- zero UUID = none (OD-65)
  provider_kind LowCardinality(String), upstream_model LowCardinality(String),
  requests SimpleAggregateFunction(sum, UInt64), tokens SimpleAggregateFunction(sum, UInt64),
  cost_micros SimpleAggregateFunction(sum, UInt64), cache_read SimpleAggregateFunction(sum, UInt64),
  saved_micros SimpleAggregateFunction(sum, UInt64) )
ENGINE = {aggregating_engine} PARTITION BY toYYYYMM(day)
ORDER BY (env_id, day, key_id, user_id, alias_id, provider_kind, upstream_model);
CREATE MATERIALIZED VIEW IF NOT EXISTS ket.ai_spend_daily_mv {on_cluster} TO ket.ai_spend_daily AS
SELECT env_id, toDate(ts) AS day, key_id,
       ifNull(user_id, toUUID('00000000-0000-0000-0000-000000000000')) AS user_id,
       ifNull(alias_id, toUUID('00000000-0000-0000-0000-000000000000')) AS alias_id,
       provider_kind, upstream_model,
       count() AS requests, sum(tokens_input + tokens_output + tokens_cache_read) AS tokens,
       sum(cost_micros) AS cost_micros, sum(tokens_cache_read) AS cache_read, sum(saved_micros) AS saved_micros
FROM ket.ai_requests GROUP BY env_id, day, key_id, user_id, alias_id, provider_kind, upstream_model;

CREATE TABLE IF NOT EXISTS ket.ai_satisfaction_estimates {on_cluster}
( env_id UUID, ts DateTime64(3,'UTC'), message_id UUID, conversation_id Nullable(UUID), user_id Nullable(UUID),
  alias_id Nullable(UUID), upstream_model LowCardinality(String),
  stage LowCardinality(String), model_version String, score Float32, predicted_rating UInt8, confidence Float32,
  top_factors Map(LowCardinality(String), Float32), explicit_rating Nullable(UInt8), retention_days UInt16 )
ENGINE = {replacing_engine}(ts) PARTITION BY toYYYYMM(ts) ORDER BY (env_id, message_id)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

The `{aggregating_engine}` and `{replacing_engine}` template variables extend 01 §6.4's `{engine}` (§22). Sort keys never hold Nullable columns: absent `user_id`/`alias_id` are the zero-UUID sentinel (OD-65, project-wide convention). Non-key columns such as `ai_requests.user_id` stay Nullable.

Risks
- `ai_requests` is wide (~70 columns). Rows are ~300 B compressed, so 1M requests/day is ~9 GB/month on disk, and the 4 vCPU reference's sustained 2.5k req/s (AI1) would be ~65 GB/day. Retention defaults matter.

---

## 18. Ops, MCP, agent, dashboard, docs

### 18.1 Ops (each `use Ket.Op`; MCP/agent tool = name with `_`)

Parity (R-3, ADR-31): every row is also a secret-key REST endpoint generated from the same registry. Each script-side capability maps to one: smartDecide → `ai.decide.run`, conversation effects → `ai.conversations.set_override/clear_override`, `ctx.spending`/`ctx.user.spending` → `ai.spend.current`, `ai.complete` from scripts → the proxy endpoints themselves (§2.1), prompt rendering → `ai.prompts.render`. Dashboard-only-looking features (playground, simulate, estimator quality) are Ops too.

| Op | Permission | Confirm |
|---|---|---|
| `ai.providers.list/get/create/update/delete/test` | `ai:read` / `ai:admin` | delete: `:destructive` |
| `ai.catalog.list/get/override/sync` | `ai:read` / `ai:admin` | — |
| `ai.direct_models.list/set` (per-model direct access toggle + `on_client_abort`, OD-57) | `ai:read` / `ai:admin` | `:production` |
| `ai.settings.get/update` (env AI settings: log level default, `auto_pin_ttl_min`, drain cap, judge sampling) | `ai:read` / `ai:admin` | `:production` |
| `ai.aliases.list/get/create/update/delete` | `ai:read` / `ai:write` | delete: `:destructive` |
| `ai.aliases.set_targets` (env) | `ai:write` | `:production` |
| `ai.routing_rules.list/create/update/delete/reorder` | `ai:write` | `:production` |
| `ai.budgets.*`, `ai.rate_limits.*` | `ai:write` | `:production` |
| `ai.virtual_keys.create/update/revoke` (wraps `keys.*` with kind `vk`) | `keys:write` | revoke: `:destructive` |
| `ai.requests.list/get` | `ai:read` | — |
| `ai.requests.get_body` | `ai:read`; masked without `pii:read` (OD-26) | — |
| `ai.conversations.list/get/set_override/clear_override` | `ai:read` / `ai:write` | — |
| `ai.spend.query` (group by key/user/alias/model, period) | `ai:read` | — |
| `ai.spend.current` (live counters as scripts see them: env, or one `user_id`) | `ai:read` | — |
| `ai.cache.stats/purge` | `ai:read` / `ai:write` | purge: `:destructive` |
| `ai.hooks.simulate` **[added]** (script version × last N logged requests → routing/cost diff; test workerd pool) | `scripts:read` + `ai:read` | — |
| `ai.decide.run` (smartDecide with the script API's input; same `Ket.AI.Decide.run/2` as the bridge op) | `ai:write` | — |
| `ai.playground.run` | `ai:write` | — |
| `ai.prompts.*`, `ai.prompts.render`, `ai.prompts.set_label` | `ai:write` | set_label in prod: `:production` |
| `ai.guardrails.*` | `ai:write` | `:production` |
| `ai.satisfaction.get_estimates` (`sk` or member only; never `pk`/`vk`, OD-60) | `ai:read` | — |
| `ai.satisfaction.model_status/retrain/evaluate/settings` | `ai:read` / `ai:write` | — |
| `ai.evals.*` (later) | `ai:write` | — |

New permissions to add to 01 §4.5: `ai:read`, `ai:write`, `ai:admin`, `ai:debug`.

Agent loop for "make long conversations cheaper":
1. `ai_spend_query` to find the cost drivers.
2. Write a `newMessage` script.
3. `scripts_test` on the test workerd pool.
4. `ai_hooks_simulate` against yesterday's 1,000 requests, which shows the estimated cost delta and cache-reset cost.
5. `scripts_deploy`, which requires confirmation in production.

Every step is audited (01 §9.3).

### 18.2 Dashboard pages (UI plan implements)

- AI overview: requests, cost, p50/p99 latency, TTFT, cache hit rate and savings, errors by provider.
- Requests: log table with filters, plus request detail (route trace, attempts, usage/cost breakdown, body viewer with redaction markers, SSE reconstruction).
- Conversations: list, timeline, overrides, satisfaction.
- Models & aliases: alias editor with usage description, per-env targets editor with live health (incl. client-abort behavior), catalog browser with the per-model **direct access** toggle (OD-57).
- AI settings: env log-level default, `ket.auto` pin TTL, drain cap, judge sampling.
- Providers: connections, test button, live breaker status.
- Routing: rules editor (expression autocomplete from the flags plan), "why" simulator.
- Budgets & limits, Virtual keys.
- Satisfaction: overview and estimator quality.
- Caching: prompt-cache analytics, response-cache stats, purge.
- Prompts, Playground, Guardrails. Later: Evals.

### 18.3 Docs deliverables (markdown in the repo, R-4)

All pages are markdown files in the repo's docs tree (08 §4 owns the layout); there is no docs site. `llms.txt` and the docs MCP serve them (07). Only the latest version is kept (OD-78).

- **Quickstarts:** "Swap your base URL" for the OpenAI, Anthropic and Google SDKs, and for raw curl. Each has a copy-paste snippet tested in CI.
- **Providers:** one page per target kind (credentials, regions, quirks).
- **Concepts:** aliases and targets; routing pipeline (with the §7.1 diagram); smart routing scripts (hook reference generated from `@ket/script-types`); smartDecide; caching (OpenRouter-parity explanation, sticky routing, the provider+model cache-key rule, response cache); conversations; budgets and limits; virtual keys and client-side use; logging and privacy (what is stored, redaction list, opt-out); satisfaction estimation (signals, SDK, estimator, evaluation); guardrails; prompts; playground.
- **Reference:**
  - `/ai/v1` OpenAPI including Ket headers and extensions, generated to markdown
  - translation capability matrix and parameter support matrix (**generated** markdown from `Ket.AI.Translate.capabilities/0` and `priv/ai/param_matrix.json`; CI fails if the committed file differs)
  - model catalog page (generated markdown)
  - error codes
  - usage/cost field reference
- **Performance:** §19 table with the latest measured values on the 4 vCPU reference.
- **Deploy:** reverse-proxy examples for the single-hostname path split (§2.1) with client TLS termination.
- **Migration guides:** from OpenRouter (field-by-field), from Portkey, and from Helicone headers.

Open questions — none.
Risks — the docs matrix drifting from behavior is prevented by generation. Prose pages need review in the `docs` CI job (examples typechecked).

---

## 19. Performance budget

Reference node: **4 vCPU / 8 GB / NVMe** (OD-39, 01 §11), client TLS terminated at the reverse proxy (OD-59). The provider is the `bench/mock-provider` (01 §11.3), extended with OA, AN and GM SSE modes, configurable TTFT, chunk rate, chunk size and error injection. This table **tightens** 01 P9/P10 and loosens nothing.

**Every throughput and memory figure below is an estimate**, re-based from the earlier 8 vCPU / 16 GB targets and confirmed or corrected by the first benchmark run on the reference node. How each was re-based: per-request latencies (p50/p99 of one request's own work) are unchanged, because one request runs on one scheduler either way; CPU-bound throughput is halved (AI1, AI2, AI6, AI7, AI10, AI12, AI14, AI20); AI3 is bounded by the single default workerd process (OD-74), not by Elixir CPU; AI9 is re-derived from memory and from AI6's chunk rate; cache sizes are cut to fit 8 GB next to the other roles.

| # | Path | Throughput (est.) | p50 | p99 | Memory (est.) | Design lever | Bench id |
|---|---|---|---|---|---|---|---|
| AI1 | Added latency, non-stream, passthrough, no hook, 32 KB body (tightens P9 10 → 3 ms) | 2.5k req/s | 0.8 ms | 3 ms | ≤ 2× body per in-flight req | plain Plug, ETS auth/route, `:json`, Finch keep-alive | `k6/ai_proxy_mock` (Ket vs direct-to-mock delta) + `ket_overhead_us` histogram |
| AI2 | Same, 1 MB body (images) | 250 req/s | 6 ms | 20 ms | — | streaming body read; lever L2 splice | `k6/ai_proxy_mock_large` |
| AI3 | Added latency with trivial sync hook (warm) | 1k req/s with 1 workerd process; scales with `KET_WORKERD_PROCESSES` up to the AI1 ceiling | 2 ms | 15 ms | — | ctx ≤ 16 KB, UDS keep-alive | `k6/ai_proxy_hook` |
| AI4 | smartDecide, decision cache hit (inside hook) | — | 1 ms | 3 ms | Cachex ≤ 64 MB | decision cache | `runtime/bench/smart_decide_cached` |
| AI5 | TTFT overhead, streaming passthrough (tightens P10 5 → 3 ms) | at AI9 load | 0.5 ms | 3 ms | — | headers sent on upstream first byte; no buffering | `k6/ai_stream_mock` (TTFB delta) |
| AI6 | Per-chunk relay overhead (passthrough) | 100k chunks/s/node at ≤ 70 % CPU | 15 µs | 150 µs | 0 extra copies | same binary to `chunk/2`; scanner `:binary.match` | `bench/ai_sse_scan` + `k6/ai_stream_mock` inter-chunk |
| AI7 | Per-chunk translation overhead | 50k chunks/s/node | 25 µs | 250 µs | ≤ 1 KB state + open tool-arg buffers | per-event state machine | `bench/ai_translate_stream` |
| AI8 | Request translation (10-turn chat, tools, 1 image ref, 32 KB) | — | 150 µs | 1 ms | — | IR as plain maps, no structs on the path | `bench/ai_translate` |
| AI9 | Concurrent streams per node (OD-59) | **10k** passthrough streams at an average 10 chunks/s each (= AI6's 100k chunks/s) | — | — | **≤ 64 KB/stream Ket-owned** (process heap + scanner + capture spill) + one upstream `:ssl` socket; total RSS at 10k ≤ 2 GB | HTTP/1 pull, capture spill to file, hibernate between chunks if idle > 1 s, client TLS at the proxy | `k6/ai_stream_mock` + `e2e/footprint_ai` (RSS sampling) |
| AI10 | Budget + rate-limit check | 2.5M checks/s/node | 2 µs | 10 µs | snapshot ≤ 1 MB per env | ETS `update_counter` | `bench/ai_budget` |
| AI11 | Routing plan (no hook): 100 aliases, 5 targets each, 50 rules | — | 20 µs | 100 µs | — | compiled rules, precomputed weights | `bench/ai_route` |
| AI12 | Response cache hit (L1) / (Valkey) | 10k req/s | 0.4 / 1 ms | 3 / 5 ms | Cachex ≤ 256 MB | key after routing, raw bytes | `k6/ai_cache_hit`, `bench/ai_cache` |
| AI13 | Conversation snapshot (owner remote) | — | 0.3 ms | 2 ms (5 ms deadline) | ≤ 512 B/conversation | `Ket.Shard` + 2 s local mirror | `bench/ai_conversation` |
| AI14 | Row emit to WAL | 25k rows/s/node | 3 µs | 20 µs | — | RowBinary built in request process | `bench/ai_row_encode` |
| AI15 | Request logged → queryable in CH | — | 2 s | 5 s | — | shared batcher (P3) | `e2e/freshness_ai` |
| AI16 | Redaction of a 32 KB body (off hot path) | 2k bodies/s/core | 0.3 ms | 1.5 ms | — | precompiled regexes, string values only | `bench/ai_redact` |
| AI17 | Breaker open → no traffic to target (local) / cluster hint | — | 1 failing request window | ≤ 1 s cluster | — | ETS counters + PubSub | `e2e/ai_failover` (chaos: mock returns 503) |
| AI18 | Failover latency on provider 503 (pre-first-byte) | — | +mock latency of 1st attempt + 1 ms | +5 ms | — | immediate next target, no sleep | `e2e/ai_failover` |
| AI19 | Satisfaction provisional estimate | — | 10 µs | 50 µs | — | pure function at emit | `bench/ai_satisfaction` |
| AI20 | Satisfaction final estimate after window close | 500 msgs/s/node | 15 s | 60 s | — | Oban `ai_async`, batched CH reads | `e2e/ai_satisfaction` |
| AI21 | Semantic cache lookup (later) | — | 8 ms | 25 ms (deadline) | — | CH HNSW | `bench/ai_semantic` |
| AI22 | Idle `ai` role overhead on a node | — | — | — | ≤ 40 MB (pools lazy, snapshot per active env) | lazy pools | `e2e/footprint` |

AI9 is CPU-bound, not memory-bound, once streams are fast: streams/node ≈ 100k ÷ (chunks/s per stream). A provider sending 50 chunks/s per stream gives about 2k concurrent streams at full rate on the reference node; long reasoning streams with pauses average far fewer chunks/s. The published claim states the 10 chunks/s profile next to the number.

How the numbers are measured:
- **Added latency** = client-observed latency through Ket − latency direct to the mock, same k6 runner and same request set, interleaved. Each request also logs `ket_overhead_us`, which is the Prometheus histogram `ket_ai_overhead_microseconds` with labels `format, translated, hook`. Nightly k6 thresholds use the delta. Production dashboards use the histogram.
- **Streams**: k6 measures TTFB (`timings.waiting`, because Ket sends headers on the upstream first byte) and total duration. Inter-chunk jitter is measured by the mock-provider's companion client `bench/ai-stream-client` (Elixir, Mint, 10k concurrent connections, reports p50/p99 chunk delay vs the mock's emit timestamps embedded in each chunk). This is needed because k6 cannot observe individual chunks **[verify k6 streaming support; if available use it instead]**.
- **Micro (Benchee)**: `server/bench/ai_*.exs` with fixtures in `bench/fixtures/ai/` (recorded real request and stream transcripts per format, anonymized). The 10 % median gate applies (01 §11.3).
- **Hardware**: Ket runs on the 4 vCPU / 8 GB / NVMe reference node (OD-39); k6, the mock provider and `bench/ai-stream-client` run on a separate load machine so they do not take Ket's CPU. A single-node run is the headline, a 3-node run is published alongside (OD-38).
- **Soak**: weekly 6 h with 5k concurrent streams. Gates: RSS growth < 5 %, no binary leak (`:erlang.memory(:binary)` flat), no Finch pool exhaustion.

Spike **S-AI-1** (first weeks of the AI track, gates AI9): on the reference node, measure per-connection memory of the upstream Erlang `:ssl` socket and the Bandit/Finch processes at 10k concurrent streams on OTP 29, client TLS terminated at the proxy.
- Pass: ≤ 64 KB Ket-owned + documented upstream TLS overhead, total RSS ≤ 2 GB, and the 100k chunks/s of AI6 at ≤ 70 % CPU.
- Fallback: tune `:ssl` buffer options; publish the measured number instead of 10k (owner sign-off).

Spike **S-AI-2**: can `Finch.stream_while` survive a read timeout so keepalive pings work (§3.3 step 9), and what are its halt semantics on HTTP/1? If it cannot, `Ket.AI.Relay` uses `Mint.HTTP1` directly. It keeps a per-host idle-connection stash: an ETS table plus an owner process; the socket owner is handed back with `Mint.HTTP.controlling_process/2` on checkin. The stash caps idle connections at 256 per host, and reuse is measured (target ≥ 99 % of streams start without a TLS handshake).

Levers held in reserve (applied only if a bench fails):
- L1: skip `:json.decode` entirely on passthrough when no rule, hook or guardrail needs body fields. Extract `model`, `stream` and the first messages with a top-level scanner.
- L2: byte-splice top-level fields instead of re-encoding.
- L3: bypass Bandit's `Plug.Conn.chunk` for raw `:ssl.send` **[only if Bandit adds measurable per-chunk overhead]**.

Decided
- Publish 10k concurrent streams/node, stating client TLS termination at the proxy and the 10 chunks/s profile, re-measured on the 4 vCPU reference (OD-59).

Risks
- Mock-based numbers exclude real provider TLS/TCP variance. The hand-run live smoke (§21) records real added latency for one cheap model per provider as a sanity check, without gating.
- The re-based figures are estimates until the first reference-node run; the published table shows "est." until then.

---

## 20. Failure modes

| Failure | Behavior |
|---|---|
| Provider outage / 5xx | breaker → fallback targets → `503 no_healthy_target` if none; alert via Alerts |
| Provider slow (TTFB) | `ttfb_timeout_ms` per alias → fallback (pre-first-byte) |
| Upstream dies mid-stream | ingress-format error event, `status=upstream_aborted`, usage estimated; no retry |
| Client disconnects | per abort behavior (§3.6): upstream cancelled (default) or drained to EOF; `client_aborted`, `abort_action`, `abandon` signal |
| workerd down / hook timeout | fail-open to pre-hook choice; hook breaker; `hook_status` recorded |
| Decision model down | smartDecide resolves `undefined` after its deadline; the hook keeps the requested model |
| Shard owner unreachable (conversation state, user spend) | 5 ms deadline → proceed without overrides / with mirror values; recorded |
| App DB down | serving continues from ETS snapshots; config changes and conversation override persistence delayed (owner retries flush with backoff, keeps dirty state in memory ≤ 100k entries then drops counters first, never overrides) |
| ClickHouse down | rows accumulate in the node WAL (01 §6.3); spend base cannot reload → counters continue from in-memory totals |
| Node crash with in-flight streams | clients see connection reset; `ai_requests_inflight` start rows without end rows are found by `Ket.AI.Jobs.ReconcileInflight` (every 5 min) → synthesized `ai_requests` rows with `status='node_lost'`, `usage_estimated=1` (input estimate only) so spend is not silently lost |
| Valkey down | global rate limits fall back to per-node share; L2 cache misses |
| Bad alias config (no targets) | validation at Op time rejects; at runtime `503 no_healthy_target` |
| Price missing for a model | `cost_micros=0`, row flag `price_missing`, dashboard warning |
| Credential revoked upstream (401) | `provider_auth_failed`, breaker open 5 min, alert to org admins |
| AI listener at `max_connections` (stream storm) | new AI connections get `503` at accept; edge listener and ingest unaffected (§2.1) |

Open questions — none.
Risks — `ai_requests_inflight` doubles small writes. If CH insert budget is tight, sample start rows for requests > 10 s only (most loss risk is long streams).

---

## 21. Testing

- **Unit**: every matrix cell (§5.3/§5.4) has a golden test. It covers both directions: `fixtures/ai/<from>/<case>.json` → expected `<to>.json`, and streams as recorded SSE → expected SSE. CI fails on any diff.
- **Property tests** (StreamData): the SSE parser on arbitrary chunk boundaries (split an event at every byte offset) produces the same events. Translation round trip `OA → IR → OA` is identity for supported features.
- **Contract tests** against `bench/mock-provider` covering error classification, retries, breaker transitions and sticky determinism (same key → same target across 3 nodes in a `LocalCluster` test).
- **SDK conformance**: official OpenAI (Node, Python), Anthropic (Node, Python) and Google GenAI (Node) SDKs pointed at Ket (mock upstream) in the `e2e` job. Each covers streaming and non-streaming, tools, and error parsing.
- **Live smoke (hand-run, non-gating)**: CI spends nothing on live models, following OD-72. A developer runs `just ai-smoke` with their own provider keys before each release: one cheap model per provider kind, covering prompt caching (two identical requests → `cached_tokens > 0` on the second), streaming and tools. Its recorded transcripts refresh `bench/fixtures/ai/`.

Open questions — none (live-smoke budget: $0 in CI, OD-72).
Risks — recorded fixtures go stale between releases. The smoke run diffs new transcripts against the fixtures and flags new event types or fields.

---

## 22. Cross-dependencies (interfaces this plan needs from others)

| Subsystem | What this plan needs |
|---|---|
| **01 architecture (registry)** | Add ID prefixes `pmv` (prompt version), `rtr` (routing rule), `bdg` (budget), `grd` (guardrail), `stm` (satisfaction model), `dst` (dataset), `evl` (evaluator), `evr` (eval run). Add error codes from §2.4. Add permissions `ai:read/write/admin/debug`. Add route prefix `/ai/v1beta` (Gemini SDK compatibility). Add CH template vars `{aggregating_engine}`, `{replacing_engine}`. Add PubSub topics `ai_health:<prv_id>`, `ai_spend:<env_id>`, `ai_playground:<run_id>`. Hook ids `ai.onResponse`, `ai.onResponse.background` (v1) and `ai.eval.score` (later) are in 03 §6.2. Reserved alias namespace `ket.*` and the `ai_requests.origin` column are registered in 01 §15. 01 §2.3: one public hostname split by path (OD-86, §2.1), `ai.conversation.newMessage` sync. |
| **Scripting plan** | Merged into 03 (see §16): `needs: ["messages"]`, `timeoutMs`. Requested (§16): sync `ai.conversation.newMessage` + `.background` variant (R-5) replacing `mode: "sync"`; `ctx.logMode` / `ai.set_log_mode`; `ctx.setAbortBehavior` / `ai.set_abort_behavior`; `Spending` env-only on `ctx.spending` plus `ctx.user.spending` (OD-04). `BaseContext` with `user` (nullable, `props`, `verified`), `config`, `clients()`. Bridge op `ai.smart_decide` → `Ket.AI.Decide.run/2`. Effect types listed in §16 are passed back to `Ket.AI.Hooks.apply_effects/2`. Interned `ModelRef` objects in the host worker. Test workerd pool access for `ai.hooks.simulate`. `events.trigger(name, ctx)` carrying `ctx.data` and the user. |
| **Ingest plan** | `Ket.Ingest.WAL.append/2` and batchers for tables `ai_requests`, `ai_bodies`, `ai_requests_inflight` (RowBinary built by `Ket.AI.Observe`). Event names `$ai_request` (if a lightweight copy into `events` is wanted for funnels: yes, a projection with key props) and `$ai_interaction` with props in §13.2. |
| **Users / Shard** | `Ket.Shard` must accept generic keys (`{env_id, {:cnv, cnv_id}}`) besides `(env_id, user_id)`. Profile cache read `Ket.Users.cached_profile(env, app_user_id, deadline_ms)`. Async `app_user_id → usr_` resolution. |
| **Flags plan** | KEX compiler reusable for routing rules and `on_client_abort.when` (`Ket.Flags.Expr.compile/2` with a custom variable schema) and `flag(key)` evaluation inside rules. Experiments can use satisfaction score and `cost_micros` as metrics. |
| **Feedback plan** | `Ket.Feedback.upsert_estimated(env_id, %{message_id, conversation_id, user_id, predicted_rating, score, confidence, model_version})` and explicit-feedback link by `message_id`. `@ket/react` feedback widget accepts a `prediction` prop fetched by the app backend with `sk` (estimates are never served to `pk`, OD-60). |
| **Compliance plan** | Consent purpose `ai_logging` query (ETS-cached). DSR deletion hooks for `ai_*` tables and `ai-bodies` objects. Retention settings `ai_body_retention_days`. |
| **Keys / Authz** | `vk` kind lookups returning the `ai_virtual_key_settings` compiled into the key ETS entry. CORS per key origins. |
| **Alerts / Pipelines** | Budget threshold and provider-down alert delivery (`Ket.Alerts.fire/2`). |
| **SDK plan** | `@ket/js` `ai` submodule (§13.2), server helper `ket.users.mintToken` (01 §4.7; `ket.ai.mintUserToken` is an alias), `ket.ai.prompts.get`. `@ket/react` `useAIMessage`, `<AIFeedback>`. |
| **UI plan** | Pages in §18.2. Chart lib (coss has none) for latency/cost series. SSE body viewer component. |
| **Agent/MCP plan** | Nothing special: Ops registry generation. `ai.hooks.simulate` output schema should render as a diff table in agent UI. |
| **Ops/deploy** | `ai` role sizing guidance for the 4 vCPU / 8 GB reference. Reverse-proxy configs that split one hostname by path (`/ai/*` → 8080, `/i/ /f/ /c/` → 8081) and terminate client TLS (required for the AI9 number). Proxy idle timeout ≥ 600 s on `/ai/*` for long streams. `KET_AI_MAX_CONNECTIONS`. |

---

## 23. Plan-level open questions and risks

Answered by the owner (10 Part 2)
1. `ctx.spending` = environment; per-user spend is `ctx.user.spending` (OD-04).
2. Owner example 1: newer users get the smarter model (OD-02).
3. Log level: `metadata` default, admin-configurable, per request via `ctx.logMode` (OD-55).
4. `ai.conversation.newMessage` is sync; `.background` is async (OD-05, R-5).
5. Managed-key pricing: moot, self-host only (OD-58, R-1).
6. Prompts and playground are v1 (OD-14, R-2).
7. Publish 10k streams/node with client TLS termination stated, re-measured on 4 vCPU (OD-59).
8. LLM judge opt-in; estimates secret-key only (OD-60).
Also applied: OD-12, OD-26, OD-29, OD-39, OD-45, OD-56, OD-57, OD-61, OD-62, OD-63, OD-64, OD-65, OD-66, OD-72, OD-78, OD-86, R-3, R-4.

Open questions — none.

Risks
- **Translation correctness** is the largest engineering risk. Mitigation: passthrough first (most traffic is same-format), golden tests per cell, strict mode by default.
- **Provider drift** (new params, signature rules like Gemini 3 thought signatures, Anthropic API versions rejecting sampling params). Mitigation: catalog capability flags, the pre-release live smoke, passthrough tolerance.
- **Memory per stream on BEAM TLS** (S-AI-1).
- **Cost accuracy** depends on catalog prices. Mitigation: OpenRouter-reported cost as cross-check, price effective dates, and a missing-price flag.
- **Legal**: logging prompts is sensitive. The privacy-first default plus redaction and DSR mitigate it, and docs must be precise about what is stored.
