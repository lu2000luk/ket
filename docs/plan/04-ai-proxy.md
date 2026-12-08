# 04 — AI proxy / gateway

Status: draft v2 · 2026-11-20 (owner answers of 10 Part 2 applied) · owner of this file: principal engineer (AI)
Scope: everything under `Ket.AI.*` and `/ai/*`. That covers the ingress APIs, the provider registry and the apiType adapters, the model kinds beyond chat (§24), format translation, the model registry and aliases, smart routing, prompt-caching parity with OpenRouter, response and semantic caches, conversations, spend, budgets and rate limits, provider credentials, prompt logging with redaction, satisfaction estimation, guardrails, prompts, the playground and evals.
Not in scope (interfaces only, §22): the script runtime and the final `.d.ts` (scripting plan), the ingest WAL and batchers (ingest plan), the KEX expression language (flags plan), Feedback storage (feedback plan), dashboard UI layout (UI plan), MCP transport (agent/MCP plan).

Follows `01-architecture.md` (§15 naming, §16 glossary, §11 budgets) and the owner rulings in `10-decisions.md` Part 2. Ket is self-hosted only (R-1): every provider, alias and script is configured by a trusted admin of the one install, so nothing here isolates admins from each other. End users of the customer's app stay untrusted: `vk` keys, user tokens, rate limits, budgets, request validation and the SSRF guard on fetched URLs exist for them. Facts that must be re-checked before code depends on them are marked **[verify]**. Features that go beyond the owner's spec are marked **[added]**. Tiers are v1 / later (R-2).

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
| A8 | Cache key rule (owner) | Every cache key (provider prompt cache affinity, response cache, semantic cache) includes `provider_id + upstream_model`. Any change of model or provider is treated as a cache reset and reported (`cache_reset_reason`). |
| A9 | Routing pipeline | requested model → alias resolution → env routing rules → conversation override → `ai.onRequest.initialPickModel` sync hook (optional `utils.smartDecide`) → target selection (capability filter → health → sticky → weighted score) → attempt loop with pre-first-byte fallback. |
| A10 | Conversation state | Owner-routed through `Ket.Shard` (hot), persisted in batches to app-DB `ai_conversations`. Hook effects (`setModel`, `setModelReasoningEffort`) are durable conversation overrides. `ai.conversation.newMessage` is sync (awaited before routing); `ai.conversation.newMessage.background` is the async variant (R-5, OD-05). |
| A11 | Spend and limits | Per-node ETS counters, gossiped every 1 s and reconciled from the ClickHouse `ai_spend_daily` view. The default limit is soft (overshoot bounded by 1 s of spend). Per-key strict reservation mode is available. Scripts read `ctx.spending` (environment) and `ctx.user.spending` (that user) (OD-04). |
| A12 | Logs | One row per request in CH `ai_requests` (through the shared WAL and batcher). Bodies go to `ai_bodies` (≤ 64 KB per side inline, larger in object storage) after redaction. Raw SSE is stored compressed and reconstructed when someone views it. Level: admin-set env default (`metadata` out of the box), overridable per request by scripts (`ctx.logMode("full")`) or by `sk` callers (`ket-log`) (OD-55). |
| A13 | Satisfaction | All v1 (OD-12). SDK interaction signals are ordinary `$ai_interaction` events. Server-side features include follow-up similarity and finish reason. Scoring goes heuristic v0, then a per-project logistic model (Scholar), with an opt-in sampled LLM judge. Estimates are evaluated against explicit thumbs and ratings and are readable with a secret key only (OD-60). |
| A14 | App API parity | Every AI capability that scripts or the dashboard use is also an Op in the registry and so a secret-key REST endpoint (R-3, ADR-31). The list is in §18.1; nothing in this plan is script-only or dashboard-only. |
| A15 | Providers are data (R-8) | A provider is a registry row: `slug`, `name`, `baseUrl`, `apiKey` (an org secret for org-level providers, a per-env project secret for project-level ones, §11), `owner` (org or project, §4.1), `apiType` ∈ `openrouter \| anthropic \| google \| openai \| custom`, optional `headers`, and for `custom` an attached conversion script. There is no vendor enum. Groq, Together, vLLM, Ollama, Azure OpenAI, Bedrock Mantle and the like are `openai` or `anthropic` providers with a different `baseUrl` (dashboard presets prefill them; presets are data, not code). The four non-custom apiTypes are the four built-in adapters (§4.2). |
| A16 | `custom` apiType (R-8) | A `custom` provider must have a script that converts **both directions**: the request from the selected client format to the provider's format, and the response (including stream chunks and usage for accounting) back to the client format. Hooks `ai.provider(slug).convertRequest / convertResponse / convertStream / convertError` (§4.4). They are sync hooks on the request path, fail closed, and outside the AI1/AI5 passthrough budgets (own rows AI23 to AI26, §19). |
| A17 | Model kinds (R-9) | Besides chat, the proxy serves `embedding`, `rerank`, `image`, `video`, `tts`, `stt` and `decision` models (§24). Kind is a property of the catalog row and of the alias. Routing, budgets, hooks, logging and the Ops registry are shared; only the client endpoint, the translation and the usage units differ per kind. |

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
| | Rerank `/ai/v1/rerank` (§24.2) **[added]** | v1 | `KetWeb.AI.Rerank` | OpenRouter |
| | Image generation `/ai/v1/images/generations` (§24.3) **[added]** | v1 | `KetWeb.AI.Images` | OpenAI, OpenRouter |
| | Video generation, async jobs `/ai/v1/videos` (§24.4) **[added]** | v1 | `KetWeb.AI.Videos`, `Ket.AI.Jobs.Video` | OpenRouter |
| | Text-to-speech `/ai/v1/audio/speech`, speech-to-text `/ai/v1/audio/transcriptions` (§24.5, §24.6) **[added]** | v1 | `KetWeb.AI.Audio` | OpenAI, OpenRouter |
| | Decision models `/ai/v1/decisions` (§24.7) **[added]** | v1 | `KetWeb.AI.Decisions` | [OpenRouter Decisions / Jev](https://openrouter.ai/docs/guides/community/jev.md) |
| | Gemini Interactions API ingress **[added]** | v1 (§25, R-22) | — | [Gemini Interactions](https://aistudio.google.com/docs/thinking) |
| | Batch API passthrough, image edits/variations, audio translations **[added]** | v1 (§25, R-22) | — | OpenRouter |
| | OpenRouter drop-in request extensions: `session_id`, `models[]` fallbacks, `reasoning{}` | v1 | `Ket.AI.Formats.OpenAIChat` | OpenRouter |
| | OpenRouter `provider{}` object (order, only, ignore, allow_fallbacks, sort, max_price, zdr, data_collection, require_parameters) **[added]** | v1 | `Ket.AI.Router` | [OpenRouter provider routing](https://openrouter.ai/docs/guides/routing/provider-selection) |
| Targets | Provider registry: any provider is `{baseUrl, apiKey, apiType}` with `apiType` ∈ `openrouter \| anthropic \| google \| openai \| custom` (R-8). No vendor enum | v1 | `Ket.AI.Providers` | OpenRouter BYOK, LiteLLM |
| | Four built-in apiType adapters: `openrouter`, `anthropic` (Messages), `google` (Gemini native), `openai` (Chat + Responses; covers OpenAI, vLLM, Ollama, Together, Groq, DeepSeek, xAI, Azure OpenAI v1, Bedrock Mantle, …) | v1 | `Ket.AI.Adapter.*` | — |
| | `custom` apiType: attached script converts request and response/stream/usage in both directions (§4.4) | v1 | `Ket.AI.Adapter.Custom` | — |
| | Presets and script templates: Azure OpenAI and Bedrock Mantle as `openai`/`anthropic` presets; Vertex AI and SigV4 Bedrock as shipped `custom` script templates (OD-62: Mantle first, Converse later) **[added]** | v1 | `priv/ai/presets.json`, `templates/ai-providers/` | [AWS Mantle Messages](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-messages-api.html) |
| | AWS Bedrock Converse (`bedrock-runtime`) for models not on Mantle **[added]** (OD-62) | v1 (§25, R-22) | `custom` template | — |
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
| | Gemini explicit cache (`cachedContents`) from `cache_control` | v1 | `Ket.AI.Adapter.Google.CacheManager` | OpenRouter |
| | Auto `prompt_cache_key` for OpenAI targets **[added]** | v1 | `Ket.AI.PromptCache` | — |
| | Exact-match response cache **[added]** | v1 | `Ket.AI.Cache` | Helicone |
| | Semantic cache **[added]** | v1 (§25, R-22) | `Ket.AI.Cache.Semantic` | Portkey |
| Conversations | Conversation id tracking, `ctx.conversation.length/usage`, `setModel`, `setModelReasoningEffort` | v1 | `Ket.AI.Conversations` | — |
| Spend | Spend counters exposed to scripts (`ctx.spending` = env, `ctx.user.spending` = user, OD-04) and to the app API (`ai.spend.current`) | v1 | `Ket.AI.Budgets.Counters` | — |
| | Budgets (env/key/user/alias; block, downgrade, notify) **[added]** | v1 | `Ket.AI.Budgets` | Portkey, LiteLLM |
| | Rate limits rpm/tpm/concurrency per key/user/env **[added]** | v1 | `Ket.AI.Budgets.RateLimit` | — |
| | Virtual keys `ket_vk_` with alias allowlist + budget **[added]** | v1 | `Ket.AI.Budgets` | Portkey |
| | Signed end-user tokens for client-side `vk` use **[added]** | v1 | `Ket.AI.Auth` | — |
| Keys | Provider `apiKey` stored as a project secret (`Ket.Vault`, per-env values), write-only through the API | v1 | `Ket.AI.Providers`, `Ket.Secrets` | OpenRouter BYOK |
| Observability | Request log, cost, latency, TTFT, tokens, cache stats | v1 | `Ket.AI.Observe` | Helicone, Langfuse |
| | Custom properties/tags, user attribution, per-user cost **[added]** | v1 | `Ket.AI.Observe` | Helicone |
| | Traces/spans grouping (`ket-trace-id`, OTel GenAI attributes) **[added]** | v1 | `Ket.AI.Observe` | Langfuse |
| | Prompt/response logging with PII redaction (regex + custom detectors, upstream redaction) + per-user opt-out | v1 | `Ket.AI.Redact` | — |
| | Log level: admin-set env default + per request (`ctx.logMode` from scripts, `ket-log` from `sk` callers, OD-55) | v1 | `Ket.AI.Observe` | — |
| Satisfaction | Interaction signals SDK (`@ket/js` `ai` module capturing `$ai_interaction`, `@ket/react` `useAIMessage`) — owner-listed | v1 | `packages/sdk-js` | — |
| | Estimator: v0 heuristic, learned per-project model, `source=estimated` feedback rows, prefilled `<AIFeedback>` widget, evaluation dashboard — owner-listed, all v1 (OD-12) | v1 | `Ket.AI.Satisfaction`, `Ket.Feedback` | — |
| | Sampled LLM judge, opt-in (OD-60) | v1 | `Ket.AI.Satisfaction` | — |
| Guardrails | PII block/redact, deny-lists, max cost/tokens, JSON-schema output check **[added]** | v1 | `Ket.AI.Guardrails` | Portkey |
| | Moderation/prompt-injection via model or provider moderation endpoint **[added]** | v1 (§25, R-22) | `Ket.AI.Guardrails` | — |
| Prompts | Managed prompts, versions, env labels, variables **[added]** (OD-14) | v1 | `Ket.AI.Prompts` | Langfuse |
| | Playground (multi-model compare, replay logged request) **[added]** (OD-14) | v1 | `Ket.AI.Playground` | Helicone |
| Evals | Datasets, evaluators (exact/regex/schema/LLM-judge/script), runs, online sampled evals **[added]** | v1 (§25, R-22) | `Ket.AI.Evals` | Langfuse |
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
| `POST /ai/v1/embeddings` | OpenAI | v1 | kind `embedding` (§24.1) |
| `POST /ai/v1/rerank` | Cohere/OpenRouter | v1 | kind `rerank` |
| `POST /ai/v1/images/generations` | OpenAI | v1 | kind `image` |
| `POST /ai/v1/videos`, `GET /ai/v1/videos/{id}`, `GET /ai/v1/videos/{id}/content`, `DELETE /ai/v1/videos/{id}` | OpenRouter-style async job | v1 | kind `video`; `{id}` is the `air_…` request id |
| `POST /ai/v1/audio/speech` | OpenAI | v1 | kind `tts`; chunked raw audio |
| `POST /ai/v1/audio/transcriptions` | OpenAI (multipart or JSON) | v1 | kind `stt` |
| `POST /ai/v1/decisions` | OpenRouter Decisions | v1 | kind `decision` |
| `GET /ai/v1/outputs/{air_id}/{index}` | binary | v1 | stored media output (§24.8); same auth as the request that made it |
| `GET /ai/v1/models` | OpenAI list | v1 | aliases + `provider/model` entries with direct access on (§2.2) that the key may use |
| `GET /ai/v1/generation?id=air_…` | OpenRouter-style stats | v1 | cost/usage lookup after the fact (reads CH; not hot path) |
| `GET /ai/v1/realtime?model=…` (WebSocket), `GET /ai/ws/google.ai.generativelanguage.{v1beta,v1alpha}.GenerativeService.BidiGenerateContent` (WebSocket) | OpenAI Realtime / Gemini Live | v1 | realtime passthrough (§25.7, #169) |

Auth: the Ket key can arrive in any of `Authorization: Bearer`, `x-api-key` (Anthropic SDK) or `x-goog-api-key` / `?key=` (Google SDK). Accepted kinds are `ket_sk_` and `ket_vk_`. A `ket_pk_` key gets `403 forbidden`. Lookup is ETS by SHA-256 (01 §4.3).

As built (Milestone D, #169, realtime §25.7): `KetWeb.AI.Realtime` (one Bandit WebSocket process per session), `Ket.AI.Realtime.Upstream` (the provider WebSocket on Mint with `mint_web_socket` 1.0.6, egress-guarded like the relay), `Ket.AI.Realtime` (usage meter). Model kind `realtime` joins `Ket.AI.Adapter.kinds/0`: `openai` serves `oa_realtime` (`<base>/realtime?model=`, off with `settings.supports_realtime: false`), `google` serves `gm_live` (`<host>/ws/google.ai.generativelanguage.<version>.GenerativeService.BidiGenerateContent`), through the optional adapter callback `realtime/2`. Decided here: on `/ai/v1/realtime` the target picks the protocol (an OpenAI model speaks OpenAI Realtime, a Google one Gemini Live); the Google SDK path takes the model from the `setup` message (rewritten to `models/<upstream>`); the key may also come as the `openai-insecure-api-key.<key>` subprotocol (browsers; `realtime` is echoed, `openai-beta.realtime-v1` becomes the `openai-beta` header). Auth and model errors are HTTP answers before the upgrade; later failures are an OpenAI `error` event (Gemini: the close reason) and close 1011 (provider) / 1008 (client). Budgets: until §10.2 budgets exist, the reservation is `Ket.AI.Spend.reserve/4` of `realtime_reserve_micros_per_minute` (node setting, default 300 000 µ$; catalog price with #75) at connect and every minute, released at close (`release/4`) when the real usage is counted. Usage: provider tokens summed (OpenAI `response.done` and input-transcription usage, Gemini `usageMetadata`: the last of each turn, committed at `turnComplete` **[verify]**; the audio format comes from the provider's `session.created/updated` only, PCM rates outside 8–48 kHz ignored), audio seconds measured from the base64 payload sizes at the session's audio format; the row (`model_kind = realtime`, `http_status = 101`, `finish_reason` `client_closed|upstream_closed|idle_timeout|max_duration`) gets `units_audio_s_in/out` (migration 0169) and `Ket.AI.Cost` prices them with `price_audio_second_in/out`. At `full`, the bodies are the client frames (JSON array) and server frames (SSE-framed) with every audio/media payload replaced by `$media` before capture. Limits: `realtime_idle_ms` (300 s, no data frame either way), `realtime_max_ms` (60 min), `realtime_max_frame_bytes` (16 MB), `realtime_connect_ms` (10 s); every `realtime_recheck_ms` (60 s) the key must still be live and the model still resolve, else close 1008 (review D fix). A realtime model is priced by tokens or by audio seconds in the catalog, not both. Not built: WebRTC (`/realtime/calls`) and provider ephemeral client secrets (they would bypass Ket's accounting; a `vk` key is the browser credential).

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
| `ket-templating` | — | `off`: leave `%{ket:prompts:…}` placeholders of this request as written, whatever the env's request templating setting (§15.1) |
| `ket-route` | — | debug: pin to a target `prv_…/upstream_model`. Needs `sk` and permission `ai:debug` |
| — | `ket_search`, `tools[{type: "ket_search"}]` (Gemini `ketSearch`) | the Ket-managed web search tool or the provider's built-in search (`source`), R-34, 16 §4–§5 |
| — | `ket_tools`, `tools[{type: "ket_tool", name}]` (Gemini `ketTool`) | opt in to script tool handlers that Ket runs in a tool loop, R-34, 16 §6.4 |

Model naming in the `model` field (or Gemini path segment):
- `<alias_slug>`, for example `cheaper`, `default`, `getUserHookedIntoProduct__smarterModel`. Resolves through the env alias mapping.
- `<provider_slug>/<upstream_model>`, for example `anthropic/claude-sonnet-5-5` or `openrouter/deepseek/deepseek-v3.2`, where the part before the first `/` is the `slug` of a provider in the registry (§4; project first, then org, §4.1 Resolution) and the rest is that provider's model id. This is direct access: it goes to that provider. It is allowed only for models whose **direct access** toggle is on in this env (OD-57): a per-model switch in the dashboard catalog browser, stored in `ai_direct_models` (§17.1), Op `ai.direct_models.set`, default off. A `vk` key additionally needs `allow_raw_models` (§10.4). Otherwise `403 model_not_allowed`.
- `ket.auto`: smartDecide across all aliases that have a usage description, pinned per conversation (§8.4).
- `ket/prompt:<slug>[@label]`: managed prompt (§15).
- Empty or missing `model`: alias `default`. `ket.auto` is used only when named, or when a routing rule routes `default` to it.

As built (Milestone F, owner 2026-11-30): **direct access default.** A project setting "New catalog models allow direct access" (`projects.settings.ai.direct_access_default`, default off as before), overridable per environment (`environments.settings.ai.direct_access_default`; absent = inherit), read and written by `ai_direct_models.get_default` (`ai:read`) and `ai_direct_models.set_default` (`ai:admin`, project scope, optional `env_id`; `enabled: null` clears the value at that scope), audited as `direct_access_default: [old, new]`. `ai_direct_models` gained `enabled` (boolean, default true, so existing rows stay on): a row is now an explicit per-model choice. Effective access to `<slug>/<model>`: an explicit on → on; an explicit off → off even with the default on; no row → on only when the effective default is on **and** the model is in the catalog for that provider (shipped, synced or an override), so an arbitrary upstream name never becomes reachable by default; its client-abort policy is then `cancel`. `ai_direct_models.set` takes `enabled: null` to remove the choice ("reset to default"); its output has `explicit`. The env snapshot carries the explicit on/off sets and the effective default (`Ket.AI.Snapshot.direct_state/3`), and routing, `ai_providers.resolve`, `/v1/models` (`Ket.AI.Catalog.direct_pairs/1`) and `ai_catalog.list/get` (`direct_access` effective plus `direct_access_source: explicit | default`) all read it; a project-level change flushes the snapshot of each of its environments. `vk` keys still need `allow_raw_models`. Dashboard: the catalog's Direct access column marks "Default (on)" or "Default (off)" while a model follows the default and the row menu offers "Reset direct access to default"; AI settings has a "Direct access" section with the project toggle ("... in all environments") and the env's "Same as project / On / Off".

### 2.3 Response headers

`ket-request-id: air_…` (the same 128-bit value as the request's `req_` id, R-31; `x-request-id` and `traceresponse` as on every public response, 13 §12), `ket-conversation-id: cnv_…`, `ket-message-id: msg_…`, `ket-model: <alias>`, `ket-provider: <prv_…>`, `ket-upstream-model`, `ket-attempts: 1`, `ket-cache: miss|hit|bypass|semantic`, `ket-route-reason: alias|rule:<rtr_id>|hook|conversation|sticky|fallback`, and `ket-warning` (repeatable); R-35 adds `ket-route-data: artificialanalysis, openrouter` when a routing decision used external benchmark or provider data (16 §13.6). Upstream rate-limit headers are passed through renamed `ket-upstream-ratelimit-*`. Our own limits use the IETF `ratelimit-*` names (01 §9.4).

The response body keeps the upstream's `model` value, so clients see the real model. In OA-format bodies Ket adds OpenRouter-shaped usage fields (§8.5).

### 2.4 Errors

Errors before the first byte use the ingress format's native error envelope, so SDKs parse them. Inside it we add Ket's stable `code` (01 §9.2) and `request_id`. Examples:
- OpenAI: `{"error":{"message","type","code":"budget_exceeded","param":null,"ket_request_id":"air_…"}}`
- Anthropic: `{"type":"error","error":{"type":"rate_limit_error","message"},"ket":{"code","request_id"}}`
- Gemini: `{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message","details":[{"@type":"ket.dev/ErrorInfo","code","request_id"}]}}`

New AI codes, to add to 01 §9.2: `budget_exceeded` (402), `model_not_allowed` (403), `unknown_model` (404), `unsupported_feature` (400), `guardrail_blocked` (400), `no_healthy_target` (503), `upstream_timeout` (504), `context_length_exceeded` (400), `provider_auth_failed` (502), `provider_script_failed` (502, a `custom` conversion script errored or timed out, §4.4). As built (#73): also `upstream_error` (502, the provider could not be reached or broke a stream). As built (#162): also `invalid_model_variant` (400, an unknown variant suffix after a model that resolves, §25.1). R-34: also `tool_failed` (502, a Ket tool handler failed with `onError: "request"`, 16 §6.1).

Decided
- Raw `provider/model` access is a per-model, per-env dashboard toggle, default off (OD-57).

Risks
- Google's SDK URL layout (`/v1beta/...`) may change to `/v1`. We register both prefixes as aliases of the same controller **[verify current SDK default]**.

---

## 3. Request lifecycle, process model, streaming

### 3.1 Process model

- Bandit runs one process per connection, which handles the request. **No extra process per request.** The relay runs inside the Bandit process: `Finch.stream_while/5` runs its callback in the caller process ([Finch](https://finch.hexdocs.pm/Finch.html)), and `Plug.Conn.chunk/2` writes from that same process.
- Finch pools: one pool per `(scheme, host, port)` per provider, under `Ket.AI.Finch`. HTTP/1 `size: ceil(KET_AI_MAX_CONNECTIONS / schedulers)` (3 000 on the 4 vCPU reference), `count: schedulers` for streaming hosts, so one provider host can carry every allowed stream. HTTP/2 pools are used only for non-streaming calls to hosts marked `h2_ok`. Pools are pre-started for active connections at snapshot load, so TLS handshakes stay off the first request. `conn_max_idle_time: 55_000` stays below typical provider idle cutoffs of 60 s **[verify per provider]**.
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
7. `Ket.AI.Adapter.<ApiType>.build/3` builds URL, headers and auth (API key, or an OAuth/SigV4 header produced by a `custom` conversion script, §4.4), and the body. For `custom` providers this step runs `ai.provider(slug).convertRequest` instead of patching the original bytes (§4.4). The body is the original bytes with top-level fields patched (`model`, `stream_options`, injected `prompt_cache_key`), by re-encoding the map. If bench shows re-encode is a bottleneck we switch to a byte splicer (§19 lever L2). [100 µs]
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

As built (Milestone D, #73): the relay is `Ket.AI.Relay` on `Mint.HTTP1` in passive mode for streamed **and** non-streamed calls (S-AI-2 decided for Mint: one code path, keepalive pings without aborting the read), so there is no Finch pool on the AI path. `Ket.AI.Conns` keeps idle upstream connections per `{scheme, host, port}` (≤ 256 per host, closed after 55 s idle); a reused connection that fails before any response byte is retried once on a fresh one, and fresh connections resolve through `Ket.Egress` (private ranges allowed, OD-29). The routes are `KetWeb.AI` (plus `KetWeb.AI.Proxy`) behind `KetWeb.PathDispatch` on the shared public listener (one port, the `ai` role gates `/ai/`; separate listeners per §2.1 stay open). Slow-client guard: the public listener sets `send_timeout: 60_000` (`ai_client_stall_ms`), so a blocked write fails and is handled as a client abort. Keepalive `: ping` comments start once client headers are sent (not during TTFB). Node settings `config :ket, Ket.AI`: `keepalive_ms` 15 s, `ttfb_timeout_ms` and `idle_timeout_ms` 300 s, `drain_max_ms` 300 s, `max_body_bytes` 32 MB, `max_attempts` 3; `ket-timeout-ms` lowers the timeouts per request (per-alias values come with #75/#80). The abort action is `ket-on-client-abort` (`sk`), else the direct-model row's `on_client_abort`, else `cancel` (the KEX form and the script effect are #80). Errors before the first byte: provider `401/403` → `provider_auth_failed`; `429` with `retry-after` ≤ 2 s retried on the same target up to `max_attempts`; other upstream statuses are passed through with their body; transport failures → new code `upstream_error` (502) or `upstream_timeout`. **[added]** Every proxied response carries `server-timing: ket;dur=<ms>` (Ket's time before the response bytes), which the P9/P10 k6 harnesses (`bench/k6/ai_proxy_mock.js`, `ai_stream_mock.js`) read; every request ends with telemetry `[:ket, :ai, :request]` (`duration_us`, `overhead_us`, `ttft_us`; ids, formats, `status` `ok|error|upstream_error|client_aborted`, `abort_action`, normalized `usage`, `usage_estimated`, `finish_reason`) for the `ai_requests` writer (#79). Until aliases (#75) the only route reason is `ket-route-reason: direct`; `GET /ai/v1/models` lists the direct models (`sk` keys; `vk` keys get none until `allow_raw_models`, #82). Gemini `:countTokens` is routed too (passthrough to `google`, else an estimate), and `/ai/v1/models/{model}:…` is an alias of the `v1beta` route.

As built (Milestone D, #80): `Ket.AI.AbortPolicy` holds the policy forms. `ai_direct_models.on_client_abort` stays a text column holding `cancel`, `drain` or the JSON `{"when":"<KEX>"}` (an Ecto type). The snapshot compiles the expression once, and the proxy evaluates it only when a client actually leaves. The KEX compiler gained a custom variable schema (`Ket.Flags.Expr.compile(src, vars: %{"a.b" => :number, "p.*" => :dyn})`; every custom variable is local, and an expression that needs server data such as `inCohort` is rejected). The variables available today are `request.model`, `request.format`, `request.stream`, `request.est_input_tokens`, `request.messages_length`, `request.has_tools`, `request.properties.<k>` (from `ket-properties`, else the OpenAI body `metadata`), `client`, `key.id`, `key.kind`, `provider.slug`, `provider.api_type`, `upstream_model`, `stream.elapsed_ms` (since the request arrived) and `stream.output_tokens_est` (content bytes / 4). **[added]** Variables beyond these (`user.*`, `conversation.*`, `spending.*`, `flag()`) arrive with the routing-rule variable set (#76). An evaluation error cancels. `ai_direct_models.set` / `.list` / `ai_providers.resolve` take and show `"cancel" | "drain" | {"when": …}`, and a `when` expression that does not compile is `invalid_input` with line and column. `ai_drain_max_ms` is the env setting `environments.settings.ai.drain_max_ms` (ms, capped at 1 h, read with the snapshot so a change applies within 60 s), else the node `drain_max_ms`; Ops `ai_settings.get` (`ai:read`) and `ai_settings.update` (`ai:admin`, 1..3 600 000 ms, 0 restores the default) read and write it. `request.properties.*` is empty for `vk` (end-user) callers, so they cannot steer a drain the owner pays for; a stored `when` that no longer compiles logs a warning at snapshot load and acts as `cancel`. Order: an `sk` caller's `ket-on-client-abort` header, then the model's policy, then `cancel`. The script effect `ai.set_abort_behavior` is parsed by `AbortPolicy.effect/1` and is applied in the same slot as the header once the AI hooks run in the proxy (#76/#78). The alias env mapping field arrives with aliases (#75), and they reuse the same type.

---

## 4. Providers (targets)

### 4.1 Provider registry (R-8)

A provider is **data**, not code. The dashboard, the Ops (`ai.providers.*`) and the app API create the same row. It is owned either by the **org** (usable by every project of the org) or by a **project** (owner choice, 2026-11-21: "Org-level + project"):

| Field | Meaning |
|---|---|
| `owner` | `org` or `project` (the `scope` input of the Ops, §20; storage in §17.1). Org-level providers cannot be `custom` in v1, because conversion scripts are project scripts (03) |
| `slug` | unique per owner (per org for org providers, per project for project providers; the same slug may exist at both levels, see Resolution below), `[a-z0-9][a-z0-9_-]{0,31}`, no `/`. The prefix of direct model names (`<slug>/<upstream_model>`, §2.2) |
| `name` | display name |
| `baseUrl` | upstream root, e.g. `https://openrouter.ai/api/v1`, `https://api.anthropic.com`, `https://generativelanguage.googleapis.com`, `http://vllm.lan:8000/v1`. Private-network hosts are allowed by default: providers are created by trusted admins (R-1, OD-29) |
| `apiKey` | write-only. Project provider: a project secret with per-env values; org provider: an org secret, one value for every project and env (`Ket.Secrets`, `Ket.Vault`; §11). Optional for keyless local servers |
| `apiType` | `openrouter \| anthropic \| google \| openai \| custom` (closed set; selects the adapter) |
| `scriptId` | `scr_` id of the conversion script; **required iff** `apiType = custom` (§4.4) |
| `headers` | optional static extra headers. Values may contain `{{apiKey}}`, which Elixir substitutes after any hook runs (so Azure's `api-key: {{apiKey}}` works without a script). `auth: "default" \| "none"` turns the apiType's default auth header off when `headers` carries its own |
| `settings` | `region` (compliance tag, 06 §5.13), `api_version` (Anthropic `anthropic-version`), `supports_responses`, `supports_rerank` and `supports_video` (openai, §24.1), `h2_ok`, `zdr`, and for `custom`: `supports_stream` and `stream_batch_ms` (§4.4) |

**Resolution** (alias targets, `<slug>/<model>` direct names, the catalog): for an env of project P, the effective provider set is the project's providers (those with `env_id` NULL or the env) plus the org's providers, where **a project provider with the same slug as an org provider wins**, and an org provider the project has disabled for itself (whole project or one env; §17.1 `ai_provider_disables`) is absent. So `<slug>/<model>` resolves project first, then org, then `404 unknown_model`. Alias targets name an explicit `prv_` id, which may be an org provider of the same org; a disabled org provider cannot be picked by new targets and an existing target to it is skipped as unhealthy (§7.6). Disabling or overriding never edits the org row. To give one project its own key for an org provider, create a project provider with the same slug (it overrides).

There is no vendor list anywhere in the code path. `priv/ai/presets.json` ships dashboard presets (OpenAI, Groq, Together, DeepSeek, xAI, Mistral, Fireworks, vLLM, Ollama, LM Studio, Azure OpenAI v1, Bedrock Mantle) that only prefill `{baseUrl, apiType, headers}`; a preset is never referenced again after the row is created.

As built (Milestone D, #138): `Ket.AI.Providers` (registry, effective set, `resolve_model/2`), `Ket.AI.Provider` (compiled form with the key in `Ket.AI.Redacted`; `headers/1` applies default auth and `{{apiKey}}`; `probe_path/1`), `Ket.AI.Presets`, `Ket.AI.Probe`. The Op grammar has one dot, so the Ops are `ai_providers.list/get/create/update/delete/test` plus **[added]** `ai_providers.presets` (lists `priv/ai/presets.json`; `create` takes `preset`, explicit fields win) and `ai_providers.resolve` (how `<slug>/<model>` resolves in an env), and `ai_direct_models.list/set` (OD-57 toggle, built here so direct names resolve end to end). Inputs are snake_case (`base_url`, `api_type`, `api_key`, `script_id`). The `scope` input is the ids: `org_id` alone = org scope (REST `/api/v1/orgs/:org_id/ai/providers`), plus `project_id` = project scope, plus `env_id` = that environment (create restricts the provider to it; update rotates the key or writes the disable only there); `Ket.Ops` resolves an `:org` Op with `project_id` to the project. The table CHECKs of §17.1 are changeset rules (SQLite cannot add table constraints), `ai_provider_disables` uniqueness is two partial indexes, `ai_direct_models.on_client_abort` is text `cancel|drain` (the KEX form is #80). `slug` is immutable (recreate to rename); leaving `custom` drops `script_id`. Presets also include OpenRouter, Anthropic and Google; `<placeholder>` base URLs must be replaced (validation fails otherwise); Mantle paths were verified in #84 (below). Headers reject hop-by-hop/Host/Content-Length names and line breaks; header values are not secret (use `{{apiKey}}`). The ETS snapshot of §4.3 is left to the hot path (#73): `effective/1` reads the DB and the 60 s secrets cache, and every change broadcasts `{:ai_providers_changed, org_id}` on `ket:ai_providers`.

### 4.2 Adapters (one per apiType)

```elixir
defmodule Ket.AI.Adapter do
  @type provider :: %Ket.AI.Provider{}                # compiled from ai_providers (§4.3)
  @callback api_type() :: :openrouter | :anthropic | :google | :openai | :custom
  @callback formats(provider, kind :: Ket.AI.kind(), upstream_model :: String.t()) :: [Ket.AI.format()]   # native formats, preferred first; [] = kind unsupported
  @callback build(provider, Ket.AI.Attempt.t(), body :: iodata()) ::
              {:ok, %Finch.Request{}} | {:error, Ket.Error.t()}
  @callback classify_error(status :: pos_integer(), headers :: list(), body :: binary()) ::
              {:retry | :fallback | :fatal, code :: atom(), retry_after_ms :: non_neg_integer() | nil}
  @callback cache_profile(provider, upstream_model :: String.t()) :: Ket.AI.PromptCache.profile()
  @callback health_probe(provider) :: {:ok, latency_us} | {:error, term}   # cheap GET (models list) for half-open probes
end
```

| apiType | Native chat formats | Auth (default) | Notes |
|---|---|---|---|
| `openrouter` | `oa_chat`, `oa_resp`; `an_msg` **[verify OpenRouter Anthropic-compatible endpoint exists; else translate]** | Bearer | Ket forwards `session_id` so OpenRouter's own sticky routing works. Its `usage.cost` is taken as the authoritative upstream cost. Ket's `provider{}` fields are stripped (Ket routes) unless the alias target sets `forward_provider_prefs: true`. OpenRouter's own routers (`openrouter/auto`, `typesafe/jev-router`) are ordinary model ids here; the model that actually served is read from the response `model` and recorded as `upstream_model_served` in the route trace |
| `anthropic` | `an_msg` | `x-api-key` + `anthropic-version` | Client `anthropic-version` / `anthropic-beta` headers are forwarded on passthrough. Translation pins the provider's `api_version` setting. Also fits Bedrock Mantle (`https://bedrock-mantle.{region}.api.aws/anthropic`, Bedrock API key as `x-api-key`, verified #84) and Bedrock Runtime with an API key (`https://bedrock-runtime.{region}.amazonaws.com/anthropic`) |
| `google` | `gm_gen` | `x-goog-api-key` | Gemini API, native, not the OpenAI-compat endpoint, because native preserves thought signatures and cache control. Vertex AI needs OAuth2 service-account tokens and a different URL layout, so it is a `custom` template |
| `openai` | `oa_chat` (+ `oa_resp` if `supports_responses`) | Bearer, or `headers` + `auth: "none"` | Any OpenAI-compatible server: OpenAI itself, Groq, Together, DeepSeek, xAI, Mistral, Fireworks, vLLM, Ollama, LM Studio, Azure OpenAI (`https://<resource>.openai.azure.com/openai/v1`, `api-key` header, no `api-version`, deployment name = upstream model; verified #84), Bedrock Mantle (`https://bedrock-mantle.{region}.api.aws/v1`, Bearer Bedrock API key, Chat + Responses) and Bedrock Runtime (`/openai/v1`) |
| `custom` | whatever the script produces; Ket sends the **client's original format** to the script (§4.4) | script-defined (`{{apiKey}}` placeholder or its own signing) | no passthrough scanner, no IR translation (§5 is bypassed) |

The kinds each apiType can serve are in §24.1. Capability filtering (§7.6) uses `formats/3`, so an alias whose target is `anthropic` and whose kind is `embedding` is rejected when targets are set (`ai.aliases.set_targets` → `invalid_input:unsupported_kind`).

As built (Milestone D, #73): `Ket.AI.Adapter` plus `Ket.AI.Adapter.{OpenAI, OpenRouter, Anthropic, Google}`. `build/3` takes a `Ket.AI.Attempt` and returns a plain `%{method, url, headers, body}` (the relay is Mint, not Finch). `formats/3` encodes the whole §24.1 table with per-kind format atoms (`oa_embed`, `gm_embed`, `rerank`, `oa_image`, `gm_image`, `oa_video`, `oa_speech`, `gm_tts`, `oa_transcribe`, `or_stt`, `gm_stt`, `or_decision`); `openai` serves `rerank` / `video` only with `settings.supports_rerank` / `supports_video`. Paths: `openai`/`openrouter` append to the versioned base (`/chat/completions`, `/responses`, `/messages` for OpenRouter, …; decisions at `<origin>/api/alpha/decisions`); `anthropic` adds `/v1` and `google` `/v1beta` unless the base already ends with a version. Body patching: `model`, `stream_options.include_usage` for OA chat streams, and for OpenRouter `provider{}` removed (unless `forward_provider_prefs`) and `session_id` from `ket-conversation-id`; Gemini bytes are never decoded. Client headers never replace the provider's auth or static headers; on Anthropic passthrough the client's `anthropic-version` wins over the provider default and `anthropic-beta` is forwarded. `classify_error/3` returns `:retry` for `429` with `retry-after`/`retry-after-ms` ≤ 2 s (capped at 60 s otherwise), `:fallback` for `408/409/425/5xx/529` and context-length `400`s, `:fatal` otherwise. `cache_profile/2` returns `%{mode: :implicit | :markers, markers, prompt_cache_key, max_breakpoints?, ttls?, explicit_resource?}` for #77. `custom` has no adapter until #139 (`no_healthy_target`). The snapshot of §4.3 is `Ket.AI.Snapshot` (ETS `:ket_ai_snapshot`, per env, 60 s TTL, flushed by provider, secret and direct-model changes on every node).

### 4.3 Provider snapshot

`Ket.AI.Provider` (the struct compiled from the `ai_providers` row) is part of the env AI snapshot (`{:ai, env_id}` in `:ket_cfg`). It holds the decrypted `apiKey` as a binary kept only in that ETS entry; the snapshot loader resolves the key secret's value for the env and runs `Ket.Vault.decrypt` once per load. An env with no value for the key secret has that provider disabled there (not an error unless a target uses it). The key is never logged and is redacted from `:observer` with a `Ket.Redacted` wrapper struct that implements `Inspect`.

### 4.4 `custom` apiType: conversion scripts

For anything that is not one of the four built-in shapes (a bespoke gateway, Vertex, SigV4 Bedrock, an in-house model server, a vendor with its own image or video API), the provider carries a script. Ket does not try to be a universal translator: it hands the script the request in the client's format and expects the provider's format back, and the reverse for responses.

**Hooks** (ids follow the 03 §6 grammar: keyed family, key = provider slug; registration `ai.provider("my-llm").convertRequest = fn`, types in 03 §7):

| Hook id | Fires when | Input (`ctx`) | Returns |
|---|---|---|---|
| `ai.provider.convertRequest:<slug>` | step 7 of §3.2, once per attempt | `provider`, `operation` (`chat`, `embeddings`, `rerank`, `images`, `speech`, `transcription`, `decisions`, `video.submit`, `video.poll`, `video.content`), `clientFormat`, `model {kind, upstreamModel}`, `request {body, stream, headers}` | `AiUpstreamRequest {method?, url?, headers?, body}`. `url` is absolute or relative to `baseUrl`. Header values may contain `{{apiKey}}` |
| `ai.provider.convertResponse:<slug>` | non-streaming upstream response complete | the same plus `upstream {status, headers, body}` | `AiClientResponse {status?, headers?, body, usage?}`. `body` is in the **client format** |
| `ai.provider.convertStream:<slug>` | streaming: a batch of upstream events arrived (and once more with `final: true`) | the same plus `events[]` (`{event?, data?, base64?}`), `state` (what the previous call returned, `null` first), `final` | `AiStreamResult {emit[], state?, usage?, error?}`. `emit` events are already in the client's stream format; Ket frames and flushes them. **As built (#84 review):** `error {code?, message?}` reports an upstream failure the script turned into an error event (e.g. a Bedrock exception frame); Ket writes the batch, ends the stream with status `upstream_error` and estimates usage. The latest non-null `usage` of any batch is kept |
| `ai.provider.convertError:<slug>` (optional) | upstream status ≥ 400 | the same plus `upstream` | `AiErrorVerdict {action: "retry" \| "fallback" \| "fatal", code?, retryAfterMs?, message?}`. Absent → default classification by HTTP status (§7.7) |

Rules:
- **Which script.** `scriptId` names a JS script (`runtime = 'js'`, 03 §9.1). The provider runs the script's active deployment in the env; with none deployed in an env the provider is unusable there (`no_healthy_target`) and the dashboard says why. Canary and rollback of 03 §9.5 therefore also cover conversion changes.
- **Both directions are mandatory.** Deploy validation rejects a script attached to a `custom` provider unless it registers `convertRequest` and `convertResponse`. `convertStream` is required only if the provider sets `supports_stream: true`; without it, streaming client requests get a single synthesized stream from the non-stream response (TTFT = full latency, response header `ket-warning: stream_synthesized`).
- **Usage for accounting** is part of the conversion output: `usage` in `AiClientResponse`, and in the last `AiStreamResult` (partial usage on abort is estimated as in §3.5). If the script returns no usage Ket falls back to estimation (`usage_estimated = 1`). Units: tokens, plus per-kind units (`images`, `audioSeconds`, `videoSeconds`, `searchUnits`, `inputChars`; §24.1), and `costMicros` if the provider reports a price.
- **Same conventions as 03 §6.2.** Sync (awaited) and request-path; no `.background` variant (registering one is a deploy error, because the call site cannot continue without the result); handlers run in the workerd pool through `Ket.Scripts.Dispatch`; the bridge ops of the script's `capabilities()` apply (`kv` for token caches, `net.fetch` for OAuth token exchange, `secrets` for signing keys); `max_handlers = 1` (only the script attached to the provider runs, never fan-out). The result is validated against its schema; invalid is an error.
- **Failure mode: fail closed.** Error or timeout → the attempt fails with `502 provider_script_failed` (counted by the breaker; the router moves to the next target, §7.7). Timeouts, default / max: `convertRequest` 50 ms / 500 ms, `convertResponse` 50 ms / 500 ms, `convertStream` 20 ms / 200 ms per batch, `convertError` 20 ms / 100 ms (**fail-open** to default classification). These rows join the 03 §6.2 catalog.
- **Translation is bypassed.** The script sees the client's original body (OpenAI chat, Anthropic Messages, Gemini, Responses, or the kind-specific shape of §24), so nothing is lost in an IR round trip. `ai_requests.translated = 1`, `egress_format = 'custom'`. Cache markers, sticky routing and the parameter support matrix (§5.3) do not apply to custom providers; the script owns parameter mapping. Response-cache and conversation features work (they sit above the adapter).
- **Binary payloads.** `body` and stream events carry JSON or UTF-8 text; binary uses `{base64: string, contentType: string}`. Inline conversion is capped at 1 MB per call; larger payloads (an STT upload, a long TTS body) return `400 unsupported_feature` for `custom` providers in v1. A custom TTS stream sends base64 chunks through `convertStream`.
- **Dry run.** Op `ai.providers.simulate_convert` runs `convertRequest` on a sample client body (and `convertResponse`/`convertStream` on a sample upstream response) against the test workerd pool and returns the produced upstream request and client response without calling the provider. The dashboard Providers page uses it as the script's test button; the agent and the app API get the same Op (R-3).
- **Secrets.** Header auth never needs the `apiKey` inside the script (`{{apiKey}}` is substituted after the hook). Signing schemes read the key's project secret by name with `secrets.get`; the usual scrub of 03 §11 applies.

**Latency budget.** A `custom` call pays two sync invokes per non-stream request (convertRequest + convertResponse): about 2 + 2 ms p50 and 15 + 15 ms p99 on the AI3 profile, so roughly 4 ms p50 / 30 ms p99 added, against 2 ms / 10 ms for P9 (01 §11.1) and 0.8 ms / 3 ms for AI1. Custom providers are therefore **excluded from the P9, P10, AI1 and AI5 gates** and measured by their own rows AI23 to AI26 (§19); the docs say so next to the apiType. First stream chunk: one invoke (the first batch flushes immediately, no coalescing wait). Later chunks are coalesced for up to `stream_batch_ms` (default 25 ms, max 250) or 64 events per invoke, so the cost per chunk is amortized and the per-chunk CPU is workerd's, not the Elixir relay's. Per-stream script state is a JSON value ≤ 4 KB round-tripped each batch (isolates are stateless, 03 §4).

As built (Milestone D, #139): `Ket.AI.Adapter.Custom` (hook calls, result validation, SSE parsing, stream synthesis, deploy check, dry run) and the custom branch of `KetWeb.AI.Proxy`; chat in all four client formats (the other operations come with their endpoints, #140 to #143). Dispatch runs only the provider's script (`Ket.Scripts.Dispatch.run/4` opt `script_id`). Decisions the plan left open:
- `ctx.request.headers` never carries the caller's credentials (`authorization`, `x-api-key`, `x-goog-api-key`, `api-key`, `cookie`, `ket-user-token`); `ctx` also has `env.id`. Header names a script returns are lowercased; hop-by-hop, `host` and `content-length` are rejected (invalid result). Merge order: `accept`/`content-type` defaults, then the provider's static `headers`, then the script's; `{{apiKey}}` is substituted in both after the hook. A relative `url` joins `baseUrl`; `method` is `GET|POST|DELETE` (default `POST`). A body object with exactly `base64` and `contentType` is binary.
- `AiUsageReport.inputTokens` is the uncached input (the IR `input`), `cacheWriteTokens` maps to `cache_write_5m`; other units pass through. Without script usage, Ket reads the usage of the converted client-format body (`Ket.AI.Usage`) and only then estimates.
- Streams: `convertStream` is used when `supports_stream` is set **and** the script has a deployed `convertStream` in the env; otherwise the upstream call is non-streamed (`ctx.request.stream = false`) and the client gets one synthesized stream (`ket-warning: stream_synthesized`): OpenAI chunks with `[DONE]`, Anthropic `message_start` … `message_stop` (tool input as one `input_json_delta`), Gemini one event, Responses `response.created` … `response.completed`. Upstream `text/event-stream` bodies arrive as parsed `{event?, data}` events, anything else as raw chunks (`data` if UTF-8, else `base64`). A batch flushes on 64 events or 256 KB; an emit `{base64}` is written as raw bytes. A failed `convertStream` ends the stream with the format's error event (`provider_script_failed`).
- Errors: `convertError` (or the default §7.7 classification) → the client gets the Ket error envelope in its format, with code `provider_auth_failed` (502), `rate_limited` (429), `context_length_exceeded`, `upstream_error` (the provider's 4xx status, 502 for 5xx) or a code the verdict names from that list; `retry` retries the same target after `retryAfterMs` (≤ 2 s) up to `max_attempts`. The provider's own error body is never passed through (it is not in the client's format).
- Deploy validation is `Ket.AI.Adapter.Custom.check_deploy/3`, run from `Ket.Scripts.Deployments` (`config :ket, Ket.Scripts.Deployments, deploy_checks:`) for dashboard/API, git and approved deploys: missing hooks → `invalid_input` with `details.missing_hooks`; providers restricted to another env are skipped. `.background` registrations already fail the manifest (`no_background`).
- Review fixes (#139): rollback runs the same deploy checks as a deploy; the 1 MB inline cap is checked before the body is decoded; `convertStream` gets `request.body` on its first call only (`null` after, keep what you need in `state`); non-SSE upstream streams arrive as complete lines (newline kept, so a codepoint is never split); SSE accepts CRLF, LF and lone CR, and an unterminated last event is still delivered at EOF; emitted `data` also splits on lone CR; an all-zero usage report counts as none (estimated) and token counts clamp to the UInt32 columns; `{{apiKey}}` substitution is a blind replace, so scripts must not copy client strings into headers.
- `ai_providers.simulate_convert` (one-dot Op grammar; `ai:write`, `risk: read`, REST `POST /api/v1/orgs/:org_id/ai/providers/:id/simulate_convert`) needs `env_id` and runs through `Ket.Scripts.Replay` (sandbox pool, `dryRun`, mocked bridge; `version_id` picks a deployed version). Inputs `body`, `client_format`, `model`, `stream`, `headers`, `upstream` (convertResponse, or convertError when status ≥ 400), `upstream_events` + `state` + `final` (convertStream), `mocks`, `deadline_ms`; output `request` (`{{apiKey}}` kept), `response`, `verdict`, `stream` (`emit`, `framed`, `state`, `usage`), `steps`.
- Telemetry rows of custom requests have `api_type: custom`, `egress_format: custom`, `translated: true`. Mock provider: `POST …/custom/generate` is the bespoke wire format the tests and AI23 to AI25 use (`bench/ai_custom_stream/mock_convert.js`); spike S-AI-3 harness and result template: `docs/spikes/S-AI-3.md` (not run, owner rule).

As built (Milestone D, #84): presets and templates are data, no adapter code (R-8).
- Presets (`priv/ai/presets.json`): `azure-openai` (v1 API, `auth: none` + `api-key: {{apiKey}}`, `supports_responses`; Foundry resources use `https://<resource>.services.ai.azure.com/openai/v1`), `bedrock-mantle-openai` (`/v1`, Bearer, `supports_responses`; some Mantle models sit under `/openai/v1`, see the model card), `bedrock-mantle-anthropic` (`/anthropic`, `x-api-key`, `anthropic-version: 2023-06-01`), and **[added]** `bedrock-runtime-openai` / `bedrock-runtime-anthropic` (Bedrock API key on `bedrock-runtime`; that endpoint has no `GET /models`, so `ai_providers.test` fails there). Verified against the AWS Mantle Messages and Responses pages (2026-11). Tests: `server/test/ket_web/ai_presets_test.exs` (each preset's path on bench/mock-provider, auth headers, an OpenAI chat client translated to Mantle Anthropic).
- Templates (`templates/ai-providers/<id>.ts` + `<id>.fixtures.json`, compiled into `Ket.AI.Templates`, copied by the Dockerfile): `vertex-ai` (service-account JSON in project secret `VERTEX_SERVICE_ACCOUNT` signs a self-signed RS256 JWT with the cloud-platform scope, so no token exchange runs on the request path; a non-JSON value is used as a ready access token; `gemini.generate` → `publishers/google/…:generateContent|streamGenerateContent?alt=sse`, `anthropic.messages` → `publishers/anthropic/…:rawPredict|streamRawPredict` with `anthropic_version: vertex-2023-10-16`, `openai.chat` → `endpoints/openapi/chat/completions` with `google/<model>`; responses and SSE pass through, usage read per format; `convertError` drops the token cache on 401/403 and fails with `provider_auth_failed`, since a retry would sign the same JWT) and `bedrock-sigv4` (IAM keys in project secrets `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`; SigV4 with service `bedrock` and the region from the host, the body sent as the signed string; `anthropic.messages` → InvokeModel `/model/<id>/invoke|invoke-with-response-stream` with `anthropic_version: bedrock-2023-05-31`, the binary AWS event stream decoded into Anthropic SSE events (a partial frame rides in the ≤ 4 KB state) and exception frames into the Anthropic `error` event; `openai.chat` / `openai.responses` → `/openai/v1/…` SigV4-signed, **[verify]** SigV4 on those routes; the region is read from `…amazonaws.com(.cn)` hosts including VPC endpoints, exception frames are also returned as `error`, usage is returned on every batch, and the forced `include_usage` chunk reaches only clients that asked for it). Each preset of `api_type: custom` names its `template`. **[added]** Op `ai_providers.templates` (`ai:read`, REST `GET /api/v1/orgs/:org_id/ai/provider-templates`) returns source, slug, secrets, preset and the fixtures (simulate_convert inputs with the expected output). The fixtures run in real workerd in `packages/script-test/test/ai-templates.test.ts` (plus the JWT verified with the public key, the SigV4 signature recomputed with node:crypto, event-stream frames split mid-frame across batches).

Decided
- Bedrock: Mantle in v1 as a preset (`openai` or `anthropic` apiType), SigV4 Bedrock and Vertex as shipped `custom` templates, Converse later (OD-62, R-8).
- apiType is a closed set of five. A new wire protocol is added by writing a `custom` script, not by changing Ket.

Risks
- Provider API drift (new params, new stream events). Mitigation: passthrough is format-agnostic beyond the scanner. Unknown SSE events are relayed verbatim in passthrough and dropped with a counter in translation. The hand-run live smoke suite runs before each release (§21).
- A buggy conversion script can corrupt accounting or break streaming for one provider. Mitigation: deploy validation, `simulate_convert`, the per-`(dpl, hook)` breaker of 03 §6.2 rule 5, and `usage_estimated` marks rows where the script gave no usage.
- Custom streaming throughput is workerd-bound (est. 100 to 250 concurrent streams per workerd process at 10 chunks/s each). Mitigation: batching, `KET_WORKERD_PROCS`, spike S-AI-3 (§19), and docs advice to use a built-in apiType whenever the server is compatible.

---

## 5. Translation

### 5.1 When translation happens

`Ket.AI.Translate.pick_format(ingress, target_formats)` returns the ingress format if the target supports it natively (passthrough), else the target's preferred format (translate). Translation goes `ingress → IR → egress`, and the response goes `egress → IR → ingress`. Streams use a per-event state machine. This section covers the chat kinds between built-in apiTypes. `custom` providers bypass it (the script converts, §4.4), and the other model kinds have their own, much smaller translation tables (§24).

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

| Parameter | OpenAI-compatible / OpenRouter | Anthropic (current models, API version pinned per provider) | Gemini | Ket behavior when unsupported |
|---|---|---|---|---|
| `temperature`, `top_p`, `top_k` | passthrough | rejected on current models (catalog `sampling: false`) | passthrough | **dropped**; response header `x-ket-dropped-params: temperature,top_p`; `ai_requests.dropped_params` column; strict mode (`ket-translation: strict-params` or `provider.require_parameters`) → `400 unsupported_feature` |
| `reasoning_effort` `none` / `minimal` | passthrough where the model lists them | no `none`/`minimal` | `thinkingLevel` nearest | **clamped** to the model's lowest level (Anthropic: `low`); header `x-ket-clamped-params: reasoning_effort=low` |
| `reasoning_effort` `xhigh` / `max` | model-dependent | supported (`low`…`max`); raise `max_tokens` ≥ 64k for these | nearest | clamped down to the model's highest level |
| Thinking disabled (`reasoning_effort: none`, `thinking: {type: disabled}`) | passthrough | not allowed on models with catalog `thinking_required: true` (e.g. Opus 5.5) **[verify]** | — | clamped to the lowest effort; header as above |
| Forced `tool_choice` (`required`, `{function}`) | passthrough | rejected on models with `forced_tool_choice: false` **[verify per model]** | `ANY` | lenient: `auto` + `strict: true` on tools + header `x-ket-clamped-params: tool_choice=auto`; strict (`ket-translation: strict`) → `400 unsupported_feature` |
| `n > 1` | passthrough | — | `candidateCount` | `400 unsupported_feature` |

The same table drives script typing hints: `setParams({temperature})` on an Anthropic-routed request is accepted, recorded as dropped in the invocation log, and never errors the hook.

As built (dev-server fix, unsupported params): the output cap of an `oa_chat` body to an `openai` provider is shaped by the adapter (`Ket.AI.Adapter.OpenAI`), so every caller (the proxy, the agent's `ket.agent.*` aliases, smartDecide / `ket.decider`, judges, classifiers, the playground, plugins) sends the same shape: `max_completion_tokens` to `api.openai.com` (current OpenAI models answer `400 unsupported_parameter` to `max_tokens`; a client's `max_tokens` is renamed), the client's own field to other OpenAI-compatible servers, unless the catalog row's new `max_tokens_param` field (`max_tokens` | `max_completion_tokens`, settable per model with an override) names it. **Self-heal**: an `openai` target's `400` whose OpenAI error `code` is `unsupported_parameter` for `max_tokens` / `max_completion_tokens`, or `unsupported_parameter` / `unsupported_value` for `temperature` / `top_p`, is retried **once** on the same target with the param renamed (lossless, any mode) or dropped (not under `strict-params`, which gets the provider's 400); the answer carries `ket-warning: params: …`. The node remembers the shape per provider and upstream model (ETS `:ket_ai_param_shapes`, owned by `Ket.AI.Router.Health`, lost on restart), so later requests go out right first; a learned drop is silent on those later requests. Upstream errors keep the provider's own message: `Ket.AI.Adapter.upstream_failure/4` reads the OpenAI / Anthropic / Gemini error envelope (secrets scrubbed) into the Ket error (`OpenAI: Unsupported parameter: …`, details `upstream_status`, `upstream_code`, `upstream_param`, `upstream_type`, `provider`), the agent's `error` event (`upstream{status, code, param, type, provider}`) and the `ai_requests.error_message` column (migration 0176).

As built (Milestone F, owner item 3b, request parameters): the provider sheet's **Request parameters** section (openai apiType) holds the upstream API (`settings.upstream_api`), the output-cap field (`settings.max_tokens_param`: `auto` | `max_tokens` | `max_completion_tokens`; `auto` keeps the rule above), params never sent (`settings.drop_params`, from `temperature`, `top_p`, `reasoning_effort`, `frequency_penalty`, `presence_penalty`, `seed`, `parallel_tool_calls`) and two toggles, both default on: **Auto-correct rejected parameters** (`settings.auto_correct_params`, the self-heal above, which now also covers the `reasoning_effort` heal) and **Save auto-corrections** (`settings.save_auto_corrections`). Per model, the catalog override takes `max_tokens_param`, `drop_params` (replaces the provider's list, `[]` included) and `force_reasoning_effort` (sent in place of the client's `reasoning_effort`). `Ket.AI.ParamCorrections.shape/3` merges, first set wins: the node's learned shape (ETS L1), the provider row's saved corrections, the catalog row, the provider settings; learned and saved drops add to the configured ones. When a healed retry succeeds (proxy or `Ket.AI.Internal`), the correction is saved per upstream model in the new `ai_providers.param_corrections` column (`{model: {max_tokens_param?, drop_params?, force_reasoning_effort?, at, warning}}`, at most 200 models, oldest dropped), audited as `ai_providers.auto_correct` by actor system `auto-corrected`, and every env snapshot reloads, so the shape survives restarts and reaches every node. The provider view returns `param_corrections`; Op `ai_providers.undo_correction` (`ai:admin`, a whole model or one `field`) removes one and clears the L1 on every node (PubSub `ai_health`). An undone correction comes back when the upstream still rejects the param. The corrections sit on the provider (org providers: every project), not per project: a rejected param is a fact of the provider and model.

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

`%Usage{input, output, cache_read, cache_write_5m, cache_write_1h, cache_write_30m, cache_write_12h, reasoning, audio_in, images_in, upstream_cost_micros}` plus a `usage_estimated` flag, and the non-token units of the other model kinds: `images_out`, `audio_seconds_in`, `audio_seconds_out`, `video_seconds`, `input_chars`, `search_units` (§24.1). A `custom` script reports the same fields (03 §7 `AiUsageReport`). The mapping:
- AN: `input = input_tokens`. `cache_read_input_tokens` and `cache_creation.ephemeral_{5m,1h}_input_tokens` are mapped separately. Total prompt = sum.
- OA: `input = prompt_tokens - cached_tokens - cache_write_tokens`. `cache_write_tokens_details.ttl_30m_tokens/ttl_12h_tokens` if present ([OpenAI caching](https://developers.openai.com/api/docs/guides/prompt-caching)).
- GM: `promptTokenCount - cachedContentTokenCount`, `thoughtsTokenCount → reasoning`.
- OpenRouter: also `usage.cost` (USD) → `upstream_cost_micros`.

Decided
- Lenient translation is the default for `ket.auto` only (auto routing may pick a target the client's format does not fully map to); every other request is strict unless it sends `ket-translation: lenient` (OD-64).

As built (Milestone D, #74)
- Code: `Ket.AI.IR` (structs and block shapes as §5.2; reasoning families `:anthropic | :google | :openai | :openrouter | :none`, `:none` = display text never replayed), one codec per format (`Ket.AI.Translate.{OAChat, OAResp, ANMsg, GMGen}`: request decode/encode, response decode/encode, stream decode/encode), `Ket.AI.Translate` (`pick_format/2`, `mode/2`, `capabilities/0`, `adjust/5`, `request/4`, `response/3`, `error/5`, `count_request/3`) and `Ket.AI.Translate.Stream` (SSE across any chunk split, events capped at 8 MB). The proxy translates whenever the target does not serve the ingress format natively; usage is still read from the upstream bytes in the egress format.
- Modes: `ket-translation: strict` (default) | `lenient` | `strict-params`. Sampling params the model does not take are dropped in `strict` and `lenient` (ADR-34) and refused in `strict-params` or with `provider.require_parameters`; to an OpenRouter target, `strict-params` is forwarded as `provider.require_parameters: true`. Efforts are clamped in every mode. `capabilities/0` cells `:no` (cross-format file ids, audio to Anthropic/Responses, server tools, `n > 1`, `json_object` to Anthropic) are 400 in `strict`/`strict-params` and dropped with `ket-warning: dropped=<feature>` in `lenient`; `:warn` cells (`detail`, parallel-tool control to Gemini, merged mid-conversation system) are translated in every mode with `ket-warning: detail_dropped | parallel_tool_calls_ignored | system_merged`. Invalid JSON tool arguments become `{"_raw": …}` with `ket-warning: invalid_tool_arguments`. Response headers: `x-ket-dropped-params`, `x-ket-clamped-params`, `ket-warning` (all CORS-exposed); the telemetry event carries `egress_format`, `translated`, `dropped_params`, `clamped_params`, `warnings` for #79's `ai_requests` columns.
- Parameter matrix: `priv/ai/param_matrix.json` holds per-apiType model-pattern rows (later rows win) with the flags `sampling`, `effort_levels`, `thinking_required`, `budget_tokens`, `forced_tool_choice`, `mid_conversation_system`, `audio_input`, `thought_signatures`, `default_max_tokens`, `max_output`; it is hand-maintained until the catalog (#75) generates it. `docs/reference/ai-parameters.md` is generated from it and `capabilities/0` by `mix ket.gen.ai_params` (a test fails when stale). Efforts clamp to the nearest listed level (ties go up); on models without levels efforts map to thinking budgets (`effort_budget_tokens`: minimal 1024 … max 63 999) and budgets map to the nearest effort (`x-ket-clamped-params: reasoning.max_tokens=<effort>`). Thinking off on a `thinking_required` model becomes its lowest effort.
- Decisions the plan left open: `n > 1` is passthrough-only (translated responses have one choice). Cross-family reasoning reaches clients as display text (Anthropic `thinking` with an empty signature, Gemini `thought` part without a signature, OpenAI Chat `reasoning` + `reasoning_details` tagged with the source `format`, Responses `reasoning` without `encrypted_content`); on replay only blocks with a real same-family signature go upstream, so a display-only block is dropped. Gemini 3 function-call turns from foreign history get the dummy signature `skip_thought_signature_validator` on their first call **[verify value]**. Gemini history without call ids gets positional ids and `functionResponse` is matched to the oldest unanswered call of the same name. Tool results to Gemini are `{"result": text}` (`{"error": text}` when `is_error`) unless the text is a JSON object. Image/document URLs are fetched through `Ket.Egress` (SSRF guard on public addresses only: the provider `allow_hosts` does not apply, `config :ket, Ket.AI, media_allow_hosts:` is its own list; 20 MB per file, at most 16 distinct URLs, 40 MB and 60 s per request) and inlined for Gemini (images, documents) and OpenAI Chat (documents). Responses egress always sends `store: false` (and `include: ["reasoning.encrypted_content"]` when reasoning is on). `count_tokens` to an Anthropic or Gemini target is translated to its count endpoint (`generateContentRequest` for Gemini); other targets keep the estimate. User ids: the client's own `user` / `safety_identifier` / `metadata.user_id` is mapped 1:1; hashing `ket-user-id` with the env salt is the identity issue's.
- Not on passthrough: the matrix only applies when Ket builds the body (translation now; script `setParams` with #76/#78 through `Ket.AI.Translate.adjust/5`). A native request is forwarded as the client sent it.
- Tests: `server/test/ket/ai/translate_test.exs` (golden request cases per ingress format × every other format in `server/test/fixtures/ai/translate/request/`, upstream responses per egress format × every ingress format in `response/`, recorded and handwritten streams in `bench/fixtures/ai/stream/` and `stream/` with expected `<case>.<ingress>.sse`; the test module doc names the switch that rewrites them; chunk-split property; OA → IR → OA identity property) and the translation cases of `server/test/ket_web/ai_proxy_test.exs` (every cell against `bench/mock-provider`, whose `think=1` / `tools=1` knobs return reasoning and a tool call in every format, plus a `GET …/media/<name>` route).

As built (owner request 2026-12-01, per-model reasoning efforts)
- Data: a model's effort levels and default come from its catalog row (`effort_levels`, now with `none`, and the new `default_effort`; set in the Add / Edit model form or `ai_catalog.override`, imported from models.dev `reasoning_options` `{type: "effort", values}`), else from `param_matrix.json` (new flag `default_effort`), else "any": every level is passed through. An empty list in the matrix still means "no effort knob" (efforts become thinking budgets); `ParamMatrix.flags/3` and `levels/3` merge the row over the matrix. `ai_catalog.list` / `get` serve the effective `effort_levels` (null when unknown or budget-only) and `default_effort` on each row for the pickers.
- Values (2026-12-01, only what the vendor docs state; anything unconfirmed is left to pass through): OpenAI from developers.openai.com/api/docs/models/<id> and /guides/reasoning (gpt-5 minimal–high; gpt-5-pro high; gpt-5.1 none–high default none; gpt-5.2 and 5.4 none–xhigh default none; gpt-5.2-pro medium–xhigh; gpt-5.5 none–xhigh default medium; gpt-5.6-sol and gpt-6-sol none–max default medium; gpt-5-mini/nano, the codex models, gpt-6-astra/luna and 6.1/6.2 are not listed). Anthropic from platform.claude.com/docs/en/build-with-claude/effort (Opus 4.5 low–high; Opus 4.6 and Sonnet 4.6 low, medium, high, max; Opus 4.7/4.8, Sonnet 5/5.5, Opus 5/5.5, Haiku 5.5, Fable, Mythos low–max; defaults high except Opus 5.5 and Haiku 5.5 medium; Sonnet 4.5, Haiku 4.5, Opus 4.1 and older take budgets only, so the shipped rows that listed levels for them were wrong and lost them). Google from aistudio.google.com/docs/thinking and docs.cloud.google.com/vertex-ai/generative-ai/docs/thinking (2.x budgets; 3 Pro low/high; 3 Flash, 3.1 Flash-Lite, 3.5/3.6 Flash minimal–high; 3.1 Pro, 3.7/3.8 Flash low–high; 4 neon/hydrogen low–xhigh, carbon/argon low–high; any other Gemini passes through). xAI from docs.grok.com/docs/guides/reasoning (grok-4.3 none–high, 4.5 low–high, 4.6/4.7 low–xhigh). DeepSeek from api-docs.deepseek.com/guides/thinking_mode (deepseek-flash and v4-pro low, high, max). Claude Sonnet 5.5 is `thinking_required` (its `thinking: disabled` is a 400).
- Policy: an effort the target does not list is set to the nearest listed level (ties go up) and noted in `x-ket-clamped-params` and the request event's `clamped_params`, the same as translation clamps; with `ket-translation: strict-params` it is `400 invalid_input` instead (translation used to clamp even then). This now also runs on passthrough: per target (`for_target`, so an alias default or rule param is checked against each target model) on the `reasoning_effort` (OpenAI Chat), `reasoning.effort` (Responses) and `output_config.effort` (Anthropic) fields. Passthrough Gemini bodies stay raw bytes, so their `thinkingLevel` is clamped only when Ket translates (shortcut). A conversation's effort override is clamped to the first target with the same levels. The OpenAI self-heal (`force_reasoning_effort`) still runs after this and wins.
- Wire format unchanged: OpenAI Chat `reasoning_effort`, Responses `reasoning.effort`, Anthropic `thinking: {type: "adaptive"}` + `output_config.effort` on models with levels (budget models keep `budget_tokens`), Gemini `thinkingConfig.thinkingLevel` (levels) or `thinkingBudget` (2.x).
- UI: the playground's and the conversation override's effort selects (`components/ai/effort.tsx`, the shared select with icons) list Default plus the selected model's levels with its default marked, every level with a hint when no model is picked or its levels are not known. Presets, routing rules and alias params edit params as JSON, so they have no picker; the catalog sheet shows the effective levels and default.
- Tests: `translate_test.exs` (matrix values, catalog over matrix, passthrough check, strict refusal, per-format encoding of xhigh/max), `ai_param_heal_test.exs` (proxy clamp, strict 400, alias default per target), `catalog_test.exs`, `catalog_import_test.exs`; Vitest `playground.test.ts`, `ai-obs.test.tsx` (picker following the model), `ai-models.test.tsx`.

Risks
- The translation surface is large and drifts with every provider release. Mitigation: golden-fixture conformance suite per cell of the matrix (§21), and the capability table is generated from code so the docs never lie.

---

## 6. Model registry, catalog, aliases

### 6.1 Catalog (`Ket.AI.Catalog`)

One row per `(provider_id, upstream_model)` (the `provider_id` scope means two providers serving the same model id can price differently), with a `kind` (`chat | embedding | rerank | image | video | tts | stt | decision`, §24.1):
- context window and max output
- pricing in integer **micro-USD per million tokens**: `price_input`, `price_output`, `price_cache_read`, `price_cache_write_5m`, `price_cache_write_1h`, `price_cache_write_30m`, `price_cache_write_12h`, `price_request`, `price_image`, and the per-kind unit prices of §24.1 (`price_audio_second_in`, `price_audio_second_out`, `price_video_second`, `price_char_in`, `price_search_unit`, plus `unit_prices` for tiered prices by size/quality/resolution)
- `cache_mode`: `explicit_markers | automatic | implicit | none`
- `cache_min_tokens`
- capabilities: `tools, vision, pdf, audio, json_schema, reasoning, effort_levels[], forced_tool_choice, sampling_params, mid_conversation_system, budget_tokens`
- `formats`

Sources, in priority order: per-org overrides (`ai_catalog_overrides`), then the daily `Ket.AI.Jobs.CatalogSync` from OpenRouter's public models endpoint for OpenRouter models **[verify response fields include cache pricing]**, then `priv/ai/catalog.json` shipped and updated each release. Sync runs only if `KET_AI_CATALOG_SYNC=true` (default true; air-gapped installs disable it). Prices carry `effective_from`, so historical cost recomputation is exact.

As built (owner request 2026-11-30, #358): **models.dev import.** `Ket.AI.Catalog.ModelsDev` reads the public `https://models.dev/api.json` (`config :ket, Ket.AI, models_dev_url:`) through `Ket.Egress`, keeps the normalized copy for an hour per node (`:persistent_term`) and serves the old copy when a refresh fails (`upstream_error` only without one); it obeys `KET_AI_CATALOG_SYNC=false` like the sync (`invalid_input`). Normalization: `cost.input/output/cache_read/cache_write` (USD per 1M) → `price_input/output/cache_read/cache_write_5m`, tiered prices left out; `kind` from `type` (`reranking` → rerank, `speech` → tts, `transcription` → stt, `realtime` → chat) else the output modalities; `limit.context/output` → `context_window/max_output`; capabilities from `tool_call`, `reasoning`, `structured_output`, `temperature` and the input modalities; `release_date` (new catalog field, a `YYYY[-MM[-DD]]` string). Ops: `ai_catalog.import_sources` (`ai:read`, org, paged by id, `q`) and `ai_catalog.import` (`ai:admin`, project, `dry_run`): every model of one source is written as a project override of the chosen Ket provider (the `ai_catalog.override` rules, one batch insert and one snapshot flush), `keep_prefix: false` drops the first `vendor/` segment, a model the provider already has (shipped, synced or overridden) is `skip`ped unless `on_conflict: overwrite`, an id that repeats once the prefix is dropped is `duplicate` (first in id order wins), data that fails validation is `invalid`; a dry run or an import that wrote nothing leaves no audit row. Tests read `bench/fixtures/ai/models_dev.json` from `bench/mock-provider` (`GET /api.json`), no network.

As built (Milestone D, #164, message transforms of §25.3 on master): `Ket.AI.Transforms` runs on the IR after alias params merge and before translation (`Translate.request_ir/6`); a passthrough request is re-encoded in its own format only when a transform changed it (or a Gemini body carried `transforms`). Entries are names or `{"id": "truncate-tool-results", "max_tokens": N}` (default 2000), at most 8; anything else is `400 invalid_input` (`reason: invalid_transforms`), also when saved in an alias's `default_params` / a target's `params_override`. Order: strip-images (only when the catalog row lists capabilities without `vision`; images become `[image omitted]`), truncate-tool-results, middle-out. middle-out pins every message up to the first user turn plus the last turn, groups an assistant tool call with its tool results, and drops from the middle until prompt + output reserve (`max_tokens` of the request, else catalog `default_max_tokens`, else min(`max_output`, ctx/4), capped at ctx/2) fits `context_window`; no catalog context, no middle-out. Estimates use a new catalog field `tokenizer` (synced from OpenRouter `architecture.tokenizer`, else by apiType) with low bytes-per-token ratios (3.0–3.5) and 1600 tokens per media part. Applied transforms: response header `ket-transforms`, telemetry `transforms_applied` (the request row field), `AiResponseContext.response.transformsApplied`. The mock provider's `max_context` knob rejects prompts over N tokens.

### 6.2 Aliases (project-level definition, env-level mapping)

- The definition `mdl_` holds:
  - `slug`, `description`, and `usage_description`: free text such as "Strong reasoning, slow, use for multi-step analysis". It feeds `ctx.models.forDeciding()` and `ket.auto`. Max 500 chars.
  - `kind`: one of the model kinds (§24.1), default `chat`. An alias serves exactly one kind; all its targets must be able to serve it (§4.2 `formats/3`).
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

**As built (Milestone D, #75).**
- Catalog sources are keyed by a preset id of `priv/ai/presets.json` (`Ket.AI.Catalog.sources/1`): a provider reads the presets with its apiType and `base_url` host, plus its apiType itself for `openrouter`, `anthropic` and `google`; an `openai`-type provider on another host (vLLM, Ollama…) has no base rows and declares its models with `ai_catalog.override`. Overrides merge field by field over the base row (`null` clears a field). Token prices are micro-USD per million tokens; `price_request`, `price_image`, `price_*_second`, `price_char_in`, `price_search_unit` are micro-USD per unit.
- The sync stores `ai_catalog_entries (source, upstream_model, effective_from, data)`, a new row only when a model's data changed, and a `{"removed": true}` row when the source stops listing it; `Catalog.entry_at/4` prices any past time. OpenRouter's `/models` does carry cache pricing (`pricing.input_cache_read`, `input_cache_write` → `price_cache_write_5m`); `pricing.image` (input images) and `web_search` are not §24.1 units and are skipped. A response with no models never tombstones the catalog. `KET_AI_CATALOG_SYNC=false` also refuses the manual `ai_catalog.sync`. Tests sync from `bench/mock-provider` (`GET …/models`, fixtures in `bench/fixtures/ai/`).
- Reserved aliases (`default`, `ket.decider` of kind `decision`) are virtual until first written; unmapped, `ket.decider` resolves to the cheapest priced chat model with `json_schema` (a `decision`-kind model first, `:free` variants skipped) among the env's usable providers. A `decision` alias accepts chat targets with `json_schema` (owner ruling). Target checks: provider in the env's effective set and not disabled, catalog kind (when known) = alias kind, `Adapter.formats/3` serves the kind, `requires` ⊆ catalog capabilities; unknown models pass with a warning.
- Targets are stored as `provider_id` (not `prv_id`) with `weight` (default 100), `priority` 0–100 and `forward_provider_prefs` (OpenRouter `provider{}` passthrough, §4.2). `on_client_abort` is two columns: `cancel`/`drain` plus `on_client_abort_when` (KEX, stored; evaluated with #80, until then `cancel`). Resolution order is priority tier, weight desc, listed order; weighted choice, health and strategies are #76. The proxy applies `default_params` (client wins) and `params_override` (target wins) by field name in the ingress format, the mapping's `retry.max_attempts` / `ttfb_timeout_ms`, and sends `ket-model: <alias>` / `ket-route-reason: alias`; a non-chat alias on a chat endpoint is `400 invalid_input` (`reason: wrong_kind`). `GET /ai/v1/models` lists mapped aliases first.
- Ops (names `<resource>.<verb>`): `ai_aliases.list/get/create/update/delete/set_targets/resolve`, `ai_catalog.list/get/override/sync`.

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
                ─▶ (4b) resolve placeholders: every `$$ket:alias=<alias>` from (4), from cached hook results (03 §6.4) or from a
                       script `ai.complete` call → hook ai.onRequest.resolveAlias (sync, optional) → else alias table + env rules
                ─▶ (5) targets(alias) → filter: capabilities ⊇ request needs, context ≥ est tokens×1.1,
                       data policy (zdr/no-train), budget-allowed, key allowlist, breaker != open
                ─▶ (6) order: priority tiers → sticky pick (if eligible) → weighted/score pick → remaining as fallbacks
                ─▶ (7) attempt loop (§7.7); cross-alias fallback chain from (4) or OpenRouter `models[]`
```

Every stage appends to `route_trace` (a list of `{stage, decision, us}`). It is stored in `ai_requests.route_trace` and shown in the dashboard. This is how "why did this go to model X" gets answered. When the request's trace is kept (R-31, 13 §15.1), the same stages are child spans of `ai.route` and the trace links back to this AI request log entry.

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
- The return value is a ModelRef, a ModelRef array (fallback chain), or `undefined` (keep the current choice). R-35 adds `{model | chain, disableFallbacks}` and fixes the chain semantics with weights, breakers and the R-27 cache (16 §14); the ctx carries benchmark and provider data (16 §13.6).
- Effects returned (`ai.set_params`, `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`, `ai.conversation.*`) are applied in order after the return value.
- Deadline: the hook's `timeoutMs` (default 50 ms, max 500 ms; **default 400 ms, max 1000 ms when the script declares `capabilities({ai:["decide"]})`**, set at manifest extraction, 03 §6.2; the deploy diff shows the TTFT cost). On timeout or error the hook fails open (the choice from stage 3 stands), the row records `hook_status=timeout|error`, and the circuit breaker opens after 5 consecutive failures for 30 s.

### 7.3b Late-bound aliases and `ai.onRequest.resolveAlias` (R-27)

- `ctx.models("<alias>")` returns a ModelRef whose `id` is `$$ket:alias=<alias>`; scripts may also return that string. Hook results, cached hook results (03 §6.4), conversation `setModel` values and script `ai.complete` calls keep the placeholder; only stage 4b turns it into a target. Retargeting an alias in the dashboard therefore applies at once, even to cached routing decisions.
- Stage 4b first invokes the optional sync hook `ai.onRequest.resolveAlias` (ctx: `alias`, the request summary, `ctx.user`, `ctx.conversation`; returns a raw ModelRef, another alias placeholder (at most 3 hops, then `alias_loop`) or `undefined`; default 20 ms, max 200 ms, fail-open; cacheable with `deps`). Without a result the alias table and the env routing rules of §7.2 resolve it.
- An unknown alias in a placeholder fails the request with `unknown_model` (the same as a requested unknown alias); `route_trace` records stage `4b` with the alias, the hook result and the resolved model.
- As built (track I, #210): `Ket.AI.Hooks.model_refs/1` gives every ModelRef `id: "$$ket:alias=<slug>"` and `resolvedId` (the `mdl_` id, or the slug of a reserved alias not stored yet); the script runtime sends a ModelRef's `id` for `setModel`, `addFallback` and `ai.complete` (smartDecide candidates stay alias names), and `Ket.AI.Conversations` stores a placeholder override as is. `Ket.AI.Router` resolves a placeholder where it is met, which covers 4b's sources: a requested model (stage 1, the future internal `ai.complete` path), a conversation override (3b, including `setModel` from the sync hooks), the hook pick and its fallback chain (4). Each resolution appends `%{stage: "4b", decision: %{alias, hops: [%{alias, result, status}], model}}` right after the entry of the stage that met it. Hops: each `resolveAlias` result that is another placeholder is one hop; a fourth is `alias_loop` (HTTP 500: the script's routing is broken). "Env rules" are the enabled rules whose `when` reads `request.model` (`RoutingRules.compiled/1` marks them `model?`), matched with `request.model` = the alias: `route` replaces it, `deny` fails the request, `params` are not applied again; other rules already ran at stage 2 and do not re-fire on a hook's pick. An unknown alias fails the request with `unknown_model` for a requested model or a hook pick; a stored conversation override and a fallback chain entry are skipped instead (a deleted alias must not break every later request of a conversation). A placeholder in the OpenRouter `models[]` body field resolves through the alias table only. The hook output cache (03 §6.4) applies to `resolveAlias` like any cacheable family; its key always includes `input.alias`. After the #210 review: a placeholder in the requested model is honored only for a secret-key caller (a virtual key's `$$ket:alias=x` is a plain alias-table lookup), an unknown alias there is rescuable by rules and hooks like a requested unknown alias, `resolveAlias` runs at most 8 times per request (later placeholders resolve through the rules and the table, trace status `budget`), and the request facts it needs are built once per request. The dashboard has no route-trace view yet (`route_trace` is in the request telemetry, not in `ai_requests`): storing it and showing stage 4b is left to the AI request page.

### 7.4 Sync-hook latency accounting

Added latency = ctx build (≤ 100 µs) + invoke (P11 warm p99 5 ms) + bridge calls the script makes (P13 p99 1.5 ms each) + effect apply (≤ 20 µs). The budget "≤ 15 ms p99 with a trivial sync hook" (§19) assumes ≤ 2 bridge calls and one sync hook. A request that runs both `ai.conversation.newMessage` and `initialPickModel` pays the invoke twice; the deploy diff shows the sum. smartDecide adds the decision-model latency (§7.5), which is bounded by its own deadline.

### 7.5 `utils.smartDecide` (bridge op `ai.smart_decide`)

Implemented by `Ket.AI.Decide.run/2` on the Elixir side:
1. Input: `{mode: "pickModel" | "classify" | "boolean", models?: DecidingSet, labels?: string[], question?: string, input?: string, instructions?: string, timeoutMs?: number}`. For `pickModel` the default `input` is ctx `lastUserMessage` plus summary fields (messages length, has tools/images, est tokens).
2. Cache: Cachex key `sha256(env, mode, candidate_set_version, normalize(input), instructions)`, TTL 10 min. A hit returns in ≤ 1 ms (bridge round trip included).
3. On miss it makes an internal proxy call to alias `ket.decider` (default mapping: the cheapest catalog model with `json_schema` capability among the env's providers, or a `decision`-kind model when one is configured (below); owner configures). It is non-streaming with structured output: schema `{"type":"object","properties":{"choice":{"enum":[…aliases]},"confidence":{"type":"number"}},"required":["choice"]}`, `max_tokens: 50`, effort `minimal` (clamped per target: `low` on Anthropic, §5.3). The system prompt lists candidates as `- <alias>: <usage_description> [cost: $, latency: fast|med|slow, caps]` (from `forDeciding()`). The decision call is logged as `ai_requests` with `origin = 'ket_feature'`, `purpose = 'decision'` and `parent_request_id`.
4. Deadline: `timeoutMs` default 300 ms, capped by the remaining hook deadline (≥ 400 ms by default for `ai:["decide"]` scripts, so the default fits). On timeout it resolves `undefined` (the script then keeps the requested model) and the invocation log records `decision=timeout`.
5. Prompt caching: the candidate-list system prompt is byte-stable per `candidate_set_version`, so decision calls hit the provider prompt cache.
6. **Decision-kind decider (§24.7).** If `ket.decider` (and the alias `ket.auto` uses) maps to a model of kind `decision` (for example OpenRouter's `typesafe/jev-1.14`), step 3 is a `POST /decisions` call instead of a structured-output chat call: `pickModel` becomes one `choice` question whose `criteria` are `alias → usage_description`, `classify` one `choice` over `labels`, `boolean` one `noul`. The answer's probabilities fill `confidence`, and a `confidence` below the env setting `ai_decide_min_confidence` (default 0, off) resolves `undefined` like a timeout. Cache, deadline and logging are unchanged (`purpose = 'decision'`). A decision-kind decider is the recommended default when available: one call, calibrated probabilities, input-token-only pricing.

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

- Classification (`Adapter.classify_error/3`; for `custom` providers `ai.provider.convertError` first, §4.4):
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

**As built (Milestone D, #76).**
- Pipeline: `Ket.AI.Router.plan/2` runs stages 1, 2, 4 to 7 (stage 3, conversation hooks and overrides, came with #78, §9); the proxy's attempt loop walks the planned targets. `route_trace` entries are `{stage: resolve|rules|hook|targets, decision, us}` and travel in the `[:ket, :ai, :request]` telemetry with `route_reason`, `hook_status`, `tags`, `log_mode`, `attempt_log` and `cache_reset_reason` for the #79 writer. `ket-route-reason` adds `debug` (the `ket-route` pin, `sk` keys; shortcut: no `ai:debug` grant check until #145) and `fallback` (a target other than the planned first one served).
- Rules: `ai_routing_rules` (env, `position` 0..n-1, at most 200) compiled into the env snapshot. The KEX compiler (`Ket.Flags.Expr.compile/2`) gained `:vars` (a custom variable schema, `prefix.*` patterns) and `:flag_fn` (`flag("<key>")`, evaluated for the user through `Ket.Flags.Snapshot.evaluate_all/3` only for the keys the rules read). `then` may combine `route` with `params`; `deny` takes `model_not_allowed | forbidden | rate_limited | budget_exceeded | guardrail_blocked | invalid_input` and an optional `message`. `key.name`, `conversation.*` and `spending.*` are null until key names reach the key cache, #78 and #79. Ops `ai_routing_rules.list/get/create/update/delete/reorder` (`<resource>.<verb>` as in #75; read Ops need `ai:read`).
- Hook: the ctx is built only when the env has a handler; `models` (every alias as a ModelRef) rides in the ctx and `@ket/script-api` prefers it over the config snapshot's empty list; `messages` only for handlers whose manifest has `needs: ["messages"]` (now mapped into the handler registry). `smartDecide` without `input` uses `ctx.request.lastUserMessage`. Picks accept an alias, `mdl_` id, `<provider>/<model>`, `raw:<provider>/<model>`, a ModelRef object, `{model}`, `{chain}` or a list; `ai.conversation.*` effects are reported as ignored until #78.
- smartDecide: `Ket.AI.Decide.run/3`, bridge op `ai.smart_decide` (named at run time from the bridge catalog: no compile-time cycle) and Op `ai_decide.run`. Chat deciders get native structured output per apiType (OpenAI/OpenRouter `response_format` json_schema, Anthropic a forced `decide` tool, Gemini `responseSchema`); a catalog `decision`-kind target gets OpenRouter Decisions (§7.5 step 6, so #144 only adds the `/ai/v1/decisions` endpoint). Results carry `status` (`ok`, `cached`, `timeout`, `error`, `low_confidence`, `no_decider`); `min_confidence` is a call input until `ai.settings.*` exists. Per-node Cachex `:ket_ai_decide` (50k entries). `ket.auto` decides per request (cached); shortcut: the per-conversation `auto_pin` waits for #78.
- Selection: `provider{}` `only`/`ignore`/`order` take provider slugs or `prv_` ids; `zdr` reads provider setting `zdr`, `data_collection: "deny"` accepts `zdr` or the new setting `no_train`; `max_price` is USD per million tokens against catalog prices; `require_parameters` needs `sampling_params` when the request has sampling fields; `sort` (`price` / `throughput` / `latency`; throughput uses TTFT until #165 measures tok/s) sorts instead of load balancing. Capability (tools, vision, json_schema) and context filters apply to known catalog rows only. `models` never reaches a provider, `provider{}` only OpenRouter (its adapter's `forward_provider_prefs`).
- Attempts: a `retry-after` ≤ 2 s 429 retries the same target only when no other target is left; otherwise every fallback verdict moves to the next target, bounded by `max_attempts` and the primary alias's `total_timeout_ms`. Exhausted: the last upstream error is passed through.
- Health: see `Ket.AI.Router.Health`: one tumbling 60 s window, PubSub topic `ai_health` (one topic, the row key names the provider), no background probe (half-open admits one live request per 5 s).
- Harness (not run, no-benchmarks rule): `bench/k6/ai_proxy_hook.js` (AI3); AI4 and AI11 have no harness yet.

**As built (Milestone D, #162: model variants and request presets, §25.1).**
- Order: before stage 1 the router runs a `preset` step (`Ket.AI.Router.prelude/2`; a `route_trace` entry `{stage: "preset"}` only when a preset or variant is present): the request preset is merged into the request, then variant suffixes are split off the model name (`Ket.AI.Variants`). A name that resolves as written is never split (`ollama/llama3:8b`, OpenRouter's own `x:free` direct names); otherwise known suffixes are peeled from the right and the rest resolves. A failed resolve whose shorter prefix resolves is `400 invalid_model_variant` (`details.variant`, `details.known`). `":nitro"` alone is the default model with `:nitro`.
- Variants: `:nitro` / `:floor` set body `provider.sort` to `throughput` / `price` (overriding the client's sort; an OpenRouter target with `forward_provider_prefs` sorts the same way); throughput is TTFT until #165. `:free` keeps known catalog rows with `price_input`, `price_output` and `price_request` 0 (unknown rows are dropped). `:thinking` needs the `reasoning` capability (known rows) and sets per-target `variant_params` between alias defaults and the client body: OpenRouter `reasoning: {enabled: true}`, OpenAI chat `reasoning_effort` / Responses `reasoning.effort` at `medium` (else the catalog's first `effort_levels` entry), Anthropic `thinking {type: enabled, budget_tokens}` (1024/2048/8192/16384 by effort, below the body's `max_tokens`; none when `max_tokens` ≤ 1024); Gemini bodies are passthrough, so only the filter applies. `:extended` sorts the selected targets by context window, largest first (stable; unknown last). `:online` appends `{"id": "web"}` to `plugins`; shortcut: Ket's own web search is #163, until then only OpenRouter targets search (natively) and `plugins`/`transforms` are dropped for other providers. `variant` (`"online:free"`, written order) travels in the plan and the `[:ket, :ai, :request]` telemetry for the #79 `ai_requests.variant` column; KEX rules see `request.variant` and `request.preset`.
- Presets: `ai_presets` (`pst_`, project, soft delete, name unique among live presets), `ai_preset_versions` (`(preset_id, version)`, immutable `template`, `note`), `ai_preset_labels` (`(preset_id, env_id, label)` → `version`; migration `20261203211620_create_ai_presets`). Template fields `model`, `provider`, `params` (not `model`, `stream`, `preset`), `system` (≤ 32 KB), `plugins`, `transforms`, `guardrails`, `log_level` (`none|metadata|full`), ≤ 64 KB. References: `model: "@preset/<name>"` (template model) or body `preset: "<name>"` (request model wins, template model when the request has none), each optionally `@<label>` (this env's label) or `@<version>`; no suffix = latest version. Merge: `params` are defaults under the body, `provider{}` merges key by key with the request's keys winning, `plugins` / `transforms` / system prompt (OpenAI chat: a leading system message unless one exists; Responses `instructions`; Anthropic `system`) apply only when the request has none, `log_level` is the initial log mode (a hook may still change it). Guardrails: the template's list plus the body's `guardrails` list (never fewer), in the plan and telemetry; shortcut: the §14 engine (#83) runs them. `preset` and `guardrails` never reach a provider. Unknown presets, labels and versions are `unknown_model`. The env snapshot holds each preset's latest and labelled versions; an explicit `@<n>` that is neither is read from the app DB. Ops `ai_presets.list/get/create/update/delete/versions/set_label/delete_label/render` (`<resource>.<verb>` as in #75): `update` stores a changed template as a new version (`unset` removes fields), `set_label` moves a label (rollback = moving it back; the audit keeps both versions), `render` shows the merged body, model, variant and guardrails without calling a model.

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
- **As built (Milestone F, owner item 3i, #360).** A conversation is a routing and caching key whether or not it is stored (§9). Key order: explicit session id > a **cache key** (`ket-cache-key` header, the body's `prompt_cache_key`, or for Anthropic the hash of the tools and system through their first `cache_control` breakpoint; a marker only in the messages is not a key, since clients move it to the latest turn and its hash would change every turn) > the history hash. A cache key outranks the history because requests sharing a cached prefix belong on one target even when they are different conversations. **Continuing conversations:** `Sticky.order/4` takes `last:` (the conversation's previous `{prv_id, upstream_model}`, from the shard entry, its volatile part when not stored) and puts that target first whenever it is still a candidate, eligible (alias `sticky`, cheaper cache reads, no `provider.order` / `ket-route`) and healthy, with no warm-up; unhealthy falls over with `sticky_unhealthy`. New conversations keep the weighted order (alias weights) or the rendezvous pick once warm. The per-target alias `sticky: false` is honoured (the proxy did not pass it before). Metrics: `ai_requests.cache_savings_micros` (CH 0177, the reads' saving against the uncached input price) and Op `ai_spend.cache` (hits, token hit ratio inputs, savings and cost per alias / provider / model, ≤ 93 days), shown in the AI spend view's breakdown.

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
- `is_byok` is always `true` (kept for OpenRouter-shaped clients): every provider uses the install's own credentials.
- `cache_discount = uncached_cost − cost`. It is negative when writes cost more than reads saved **[verify sign convention against OpenRouter responses]**.
- AN and GM responses are unchanged in the body, so native SDK types stay valid. Cost is exposed in headers `ket-cost-micros`, `ket-cache-read-tokens` and `ket-cache-write-tokens`. For streams these go in the trailing log row only, since headers are already sent; OA gets in-band usage.
- Internally everything is micros in `ai_requests`: `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`.
- Dashboard: hit rate (`cache_read / total_prompt`), savings and write overhead by alias, provider and target, plus "cache resets" counted by `cache_reset_reason` (`model_change | fallback | sticky_unhealthy | conversation_set_model | effort_change`).

As built (Milestone D, #77):
- Modules: `Ket.AI.PromptCache` (markers, §8.3, plus the shared per-node Cachex `:ket_ai_prompt_cache` in the `ai` role), `Ket.AI.Router.Sticky` (§8.4), `Ket.AI.Cost` and `Ket.AI.CacheReport` (§8.5), `Ket.AI.Adapter.Google.CacheManager` (§8.6). The passthrough proxy uses them now. The translator (#74) calls `PromptCache.to_anthropic/1`, `strip/1`, `last_marker/1`, `reject_cached_content/2` and `CacheManager.apply/4`. The router (#76) calls `Sticky.order/4` with its breaker predicate (`healthy?`).
- Passthrough edit: OpenRouter-style content-part `cache_control` sent to an `openai` apiType target is removed. For models in the provider setting `prompt_cache_breakpoint_models` (id prefixes) it becomes `prompt_cache_breakpoint{ttl}` instead. `openrouter` targets keep the markers.
- Prices: until the catalog (#75) exists, prices come from the provider setting `prices` (`{"<upstream model>" | "*": {price_*: micro-USD per M tokens}}`). With no prices and no upstream cost, `cost`, `cost_details` and `cache_discount` are left out. Ket does not report a made-up 0. The token fields are always set. When prices are unknown, sticky eligibility treats every built-in apiType target as caching.
- Gemini explicit caching is turned on per model by the provider setting `explicit_cache_models` (id prefixes). The minimum prefix size is `cache_min_tokens` (default 1024, estimated as bytes / 4). Concurrent misses make one create.
- Non-streamed responses in every format get the `ket-cost-micros` / `ket-cache-*` headers. They are not limited to AN/GM. Telemetry `[:ket, :ai, :request]` carries `cost_micros`, `uncached_cost_micros`, `cache_savings_micros`, `sticky` and `cache_reset_reason` for the `ai_requests` writer (#79).
- A derived sticky key is warmed by any response with cache reads. A `prompt_cache_key` fallback key activates like a derived key. The auto `prompt_cache_key` rate is counted per node. Review fixes (#77): the auto key goes only to providers with the setting `prompt_cache_key` (default true for `openrouter` and `api.openai.com`, since strict OpenAI-compatible upstreams reject unknown fields); its shard count comes from the previous full minute (stable within a minute), without a conversation id requests spread at random over the shards, explicit keys are never sharded, and rates live in their own Cachex `:ket_ai_prompt_rpm`. A price entry without `price_input` and `price_output` gives no cost, a nonzero cost is at least 1 micro, and OpenRouter BYOK cost is the fee plus `cost_details.upstream_inference_cost`. The `ket.auto` pin (OD-63) is left to conversations (#78). Gemini bodies are not decoded on the hot path, so they get explicit sticky keys only.
- The mock provider simulates caching: with the `cache=1` knob a repeated prompt reports cache reads, and the first request reports writes. It also serves `POST …/cachedContents`.

### 8.6 Gemini explicit cache manager (v1)

`Ket.AI.Adapter.Google.CacheManager`: when a request carries markers and targets a GM model with `cache_mode: explicit`:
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
- As built (#83): `Ket.AI.Cache`; Ops `ai_cache.stats` (per-node entries, bytes, hit/miss/write/bypass counters, cluster-wide via `:erpc`) and `ai_cache.purge` (`model` = the requested name, `key_prefix`). Header TTL default 1 h, capped at 7 days. The key also holds the op (chat vs count_tokens) and is computed after prompts are rendered and pre guardrails redacted, so a hit is rehydrated with the current request's placeholders; post guardrails run again on every hit. L2 entries carry their expiry and live under `ket:aic:<env_id>:<model hash>:<key>`, so purges by model and prefix reach Valkey with `SCAN`. `n > 1` (Gemini `candidateCount > 1`) answers `ket-cache: bypass` with a `ket-warning`; `refresh` also reports `bypass`. Hits count 0 usage and report the original as `saved_usage` in the telemetry row (`saved_micros` is priced by #79 with the catalog). Alias-level `response_cache` config arrives with aliases (#75): until then only `ket-cache` opts in, so "tools → opt-in only" holds by construction.

### 8.8 Semantic cache (later) **[added]**

- Only on explicit opt-in per alias.
- Key space: `(env_id, prv_id, upstream_model, sha256(system + tools))` partition plus the embedding of the last user message (embedding alias `ket-embedder`).
- Store: CH table `ai_semantic_cache` with a `vector_similarity('hnsw', 'cosineDistance')` index (CH ≥ 25.8) ([CH ANN indexes](https://clickhouse.com/docs/engines/table-engines/mergetree-family/annindexes)).
- Threshold default 0.97. Lookup deadline 25 ms, after which it misses.
- Never used when the conversation has more than 1 user turn, unless the alias opts into it.
- As built (#167, promoted to v1 by §25.8): `Ket.AI.SemanticCache`. Settings live in the env mapping's
  `response_cache.semantic` (`ai_aliases.set_targets`): `enabled`, `threshold` (default 0.95 per §25.8, which
  supersedes 0.97 above), `ttl_s` (3600, ≤ 30 days), `scope` `user` (default; the `ket-user-id` header, else the
  body's `user` / `safety_identifier` / `metadata.user_id`; no id → `bypass`) or `shared`, `embedding_model`
  (default `ket-embedder`: an ordinary project alias of kind `embedding`, not a reserved one), `multi_turn`,
  `allow_tools`, `allow_high_temperature` (each default false: requests with more than one user turn, any tools, or
  `temperature` > 0.5 bypass), `lookup_timeout_ms` (25) and `embed_timeout_ms` (2000). The partition hashes the env,
  provider, upstream model, format, stream flag, scope user, the body without its turns or Ket-dropped fields (so
  system prompt, tools and params must match) and every turn before the last user message; the vector is that last
  user message's. Lookup runs after an exact-cache miss; a hit replays the stored value like an exact hit (`ket-cache:
  hit`, `ket-cache-semantic: hit`, `ket-cache-similarity`), else `ket-cache-semantic: miss | timeout | bypass` (with
  `ket-warning`) and the answer is stored in the background. `ket-cache: off` skips both caches, `ket-cache:
  on;semantic=off` keeps the exact one. Telemetry adds `semantic_cache` and `cache_similarity`; `ai_cache.stats` adds
  semantic counters and `ai_cache.purge` also deletes semantic rows (`semantic: false` or `key_prefix` skips that).
  Store: CH `ai_semantic_cache` (migration 0167) searched with exact `cosineDistance` inside one `(env_id,
  partition)` primary-key range: the HNSW index is left out because it needs one fixed dimension per table and a
  partition holds few rows. Embedding calls go through `Ket.AI.Internal` (`origin: ket_feature`, `purpose:
  semantic_cache`). Also added: the alias mapping's exact `response_cache {enabled, ttl_s}` now opts requests without
  tools into the §8.7 cache. Tested against `bench/mock-provider` (`embed=bow` bag-of-words vectors) with the golden
  `bench/fixtures/ai/semantic/near_duplicates.json`.
- As built (review D #167): `scope: user` for an end-user key (`vk`) is the key itself (its claimed ids are ignored);
  only server keys name the user. An absent `temperature` counts as the provider default (1.0) and bypasses. A
  request with images, files, audio or documents in any turn bypasses (`non-text content`). `ket-cache: refresh`
  embeds and writes but never reads the semantic cache, and an explicit `ttl=` applies to the semantic write. The
  embedded text is capped at 8192 characters.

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

**As built (Milestone D, #78).**
- Identity: `Ket.AI.Conversations.identify/5`. Explicit keys (`session_id` body > `x-session-id` > `ket-conversation-id`, ≤ 256 bytes) are scoped by env; a `cnv_` id sent back names that conversation directly. Derived keys hash the canonical first system/developer message and first other message, scoped by the `usr_` id, else the key id; Gemini bodies are not decoded for this, so Gemini needs an explicit key. The `cnv_` id is **derived** (`Ket.ID.derive_conversation/2`: `SHA-256("ket:cnv:v1" ‖ env ‖ key_hash)`, version 8) instead of a UUIDv7 minted by the owner, so the request path is a pure read and every node names a key alike. `count_tokens` requests are not messages.
- State: shard key `{env_id, {:cnv, cnv_id}}`, the entry is the `:cnv` field of the key's shard state (persisted by the shard's own store, `shard_state`), plus `ai_conversations` (§17.1 plus `external_id`, `messages`, token counters, `metadata`, `ended_at`; `model_override` is text: `mdl_` id, reserved slug or `<provider>/<model>`) written by `Ket.AI.Conversations.Writer` (state role, 1 s batches, a failed batch is dropped and rewritten on the next change since the shard is authoritative). Request path: one `Ket.Shard.read/3` with `conversation_timeout_ms` (5); timeout → no overrides, `conv_state=timeout`. Sync-hook effects and the `ket.auto` pin are casts to the owner; counters after the response are a cast (`record/2`); Op writes are durable runs. shortcut: no 2 s Cachex mirror (a local owner read is an ETS lookup; add the mirror if remote reads show in AI13). `auto_pin` persists with the entry (harmless).
- Pipeline stage 3 (`Ket.AI.Router`, trace stage `conversation`): `ai.conversation.started` (new conversations only) then `ai.conversation.newMessage`, chained (a handler's setModel shows in the next one's ctx), fail-open; request effects (`ai.tag`, log mode, abort) apply to this request; conversation effects persist and apply now (3b): `model_override` → route reason `conversation`, `effort_override` → `reasoning_effort` (OpenAI chat), `reasoning.effort` (Responses), `output_config.effort` (Anthropic; Gemini unchanged until #74), clamped to the first target's catalog `effort_levels` (Anthropic default `low..max`), `params_override` (`temperature`, `maxTokens`). `initialPickModel`'s setModel applies to this request when it picks nothing; its pick drops the `ket.auto` pin. Routing-rule vars `conversation.length` / `conversation.tokens` are filled. The mid-conversation Anthropic effort system message is not built (availability unverified).
- `ket.auto` pins per conversation for `auto_pin_ttl_min` (`config :ket, Ket.AI`, 60; the env setting arrives with `ai.settings.*`), refreshed on use, dropped by setModel or a hook pick, ignored when the alias left the deciding set.
- Proxy: `ket-conversation-id: cnv_…` and `ket-message-id: msg_…` (the client's `ket-message-id` when it is a `msg_` id); telemetry adds `conversation_id`, `message_id`, `parent_message_id`, `conv_state`, `conversation_hook_status`; `cache_reset_reason` is `conversation_set_model` when an override moves the conversation off its last target, `effort_change` on an effort change. After a served response: counters, cost at catalog prices, last target; then `ai.conversation.started.background` (new) / `newMessage.background` with this request's usage counted (`requests` includes it), effects from the next request.
- `ai.conversation.ended` **[added]**: `Ket.AI.Jobs.ConversationsEnded` (cron `*/5`) ends conversations idle for `conversation_idle_ms` (30 min; the owner checks it saw no newer request) and runs the hook (trigger id per end, so a reopened conversation's second end is not deduped); a later request reopens the conversation. The same job deletes conversations ended more than `conversation_retention_ms` (90 days) ago, row and `shard_state` entry (`purge/1`).
- Hardening (review): explicit keys must be UTF-8 without NUL; `cache_control` keys are left out of the derived hash; the writer never overwrites an `ai_conversations` row of another env (a client may send any `cnv_` id); the effort override is clamped after the model override is resolved; non-scalar `setMetadata` values are ignored.
- Ops `ai_conversations.list/get/set_override/clear_override` (§18.1 names with `_`; `conversation` is a `cnv_` id or the app's id, so an app can pre-set overrides). `ctx.spending` is zeros until #79; `conversation.messages()` needs body logging (#79). DSR deletion of `ai_conversations` waits for the `Ket.Compliance` DSR job.
- Owner example 4 (03 §8) runs as a deployed Elixir hook through the proxy against bench/mock-provider (`test/ket_web/ai_conversations_test.exs`); the JS form is covered by `@ket/script-test`.

**As built (Milestone F, owner item 3i, #360): conversations without storage.**
- Setting **"Store conversations"** (project value, per-env override, `settings.ai.store_conversations`, default on, in the env AI snapshot; Ops `ai_conversations.get_storage` / `set_storage`, `ai:admin`). A virtual key's `store_conversations` (null inherits) overrides it; the request header `ket-store-conversation: false` turns it off for one request from any key, `true` turns it on only from an `sk` key (an end user cannot re-enable history an admin turned off).
- Off: no `ai_conversations` row, no `shard_state` entry, no per-user history, and no conversation bodies (the request's log level is capped at `metadata`, `log_level_source = conversation`). The conversation is still identified and returned (`ket-conversation-id`), the request rows carry its `cnv_` id and `conv_source`, and sticky routing works.
- Decision on hooks (the owner asked to choose): a **short-TTL in-memory variant**, not "no persistence". The entry lives at the conversation's `Ket.Shard` owner in the volatile `:cm` field (never flushed, so no `shard_state` row; every node reads it, as for stored ones), expiring after `conversation_idle_ms` idle or earlier on the shard's idle eviction or a handoff, so `ai.conversation.*` hooks see `ctx.conversation` (`stored: false`) with turns and usage, and `setModel` / effort / metadata overrides stick for as long as the entry lives. `ai.conversation.ended` never fires for an unstored conversation, and `ai_conversations.set_override` / `clear_override` answer `conflict` for one.
- Identity: `identifiedBy` / `identified_by` = `explicit` (session_id, x-session-id, ket-conversation-id), `cache_key` (`ket-cache-key`, then `prompt_cache_key` when there is no history to hash; scoped by user or key like the history hash) or `history`. The "prefix" that identifies a continuing conversation is its opening (first system/developer + first other message), the one prefix every later turn shares. Hashing "all but the last turn" would need the previous response's bytes to chain turns and breaks on regenerations and edits; the opening keeps one stable id per conversation with no state.
- Stored rows gain `identified_by`, the pinned target (`provider_id`, `provider`, `upstream_model` of the last turn), the last `key_id` / `alias_id` and `cache_hits` (turns that read the cache). The stored user is the request's verified user (ket-user-token or a key's bound user), fixing an empty user when only the row had it.
- `ai_conversations.list`: filters `user_id`, `key_id`, `alias_id`, `provider_id`, `q` (a `cnv_` id or the app's id), `source` `auto` (stored while the setting is on) / `stored` / `requests`; `requests` derives conversations from `ai_requests` of the last 30 days (`Ket.AI.Observe.Read.conversations/3`: turns, tokens, cost, cache hits and savings, last target, key, alias, user, identification; no bodies, no overrides). `ai_conversations.get` falls back to the same derivation. The dashboard's Conversations page and the user page's AI conversations tab read it either way.

---

## 10. Spending, budgets, rate limits, virtual keys

### 10.1 Counters

- Scopes: `env`, `key`, `user` (app user), `alias`, `conversation` (in §9 state).
- Windows: every `WindowUnit` (minute, hour, day, week, month, year), calendar-aligned in the project timezone (01 §4.9; default UTC, so day and month behave as before). Rolling 1 min is used for tpm/rpm.
- Each value is `{requests, tokens, cost_micros}`.
- Per-node deltas live in ETS `:ket_ai_spend` (`update_counter`).
- **env/key/alias:** every 1 s each `ai` node broadcasts its non-zero deltas on PubSub `ai_spend:<env_id>`. Receivers add them to a `remote` column. Total = local + Σ remote.
  - At boot or period rollover the base comes from CH `ai_spend_daily` (sum for the period; the hourly rollup is used when the project timezone is not UTC or the window is an hour, and minute windows start from the last hour of raw rows, 01 §4.9), queried once per env lazily.
  - Error is bounded by 1 s of cluster spend plus lost broadcasts. Anti-entropy reloads from CH every 5 min.
- **user:** user counters live in the `Ket.Shard` owner of `(env_id, user_id)`. Proxy nodes send deltas as a batched cast every 1 s. Reads use a local Cachex mirror (TTL 1 s, refreshed asynchronously on access), so the budget check never waits on the network.
- **Script view (OD-04):** `ctx.spending` is always the **environment** (all six windows `{minute, hour, day, week, month, year}` of `{requests, tokens, costMicros}`). Per-user spend lives under the user: `ctx.user.spending` (same shape; absent when `ctx.user` is null). Key and alias spend are not on ctx; they come from Op `ai.spend.query`. The app API reads the same numbers with Op `ai.spend.current` (`env`, or `user_id` for one user).
- As built (Milestone D, #79): `Ket.AI.Spend` (ETS `:ket_ai_spend`, one row per `(env, scope, id, unit, window_start)` with `local`, `remote` and `base` columns; `Ket.AI.Window` is the 01 §4.9 window math). `tokens` = input (uncached) + output + cache reads + cache writes, the same sum in the rollups. Deltas go out every 1 s on one PubSub topic `ai_spend` for all envs (not one per env: every `ai` node serves every env); a node ignores its own. The base is only needed for windows that started **before this node booted**: `[window_start, boot)` is summed once per env, lazily (the first count or read of the env starts it; `ai_spend.current` waits for it, the hot path never does), for the current and previous window of each unit. It reads the new **15-minute rollup `ai_spend_15m`** (exact for every calendar window in any timezone, because every UTC offset is a multiple of 15 minutes) plus raw `ai_requests` rows for the last partial quarter hour and for minute windows; the plan's hourly rollup is not built (it is not exact for +05:30/+05:45 zones). Anti-entropy every 5 min raises `remote` to `ClickHouse total − base − local` where that is larger (repairs lost broadcasts, never lowers). A window is pruned once the window after it has ended. Cost is `Ket.AI.Cost.of/2`: the provider-reported cost (OpenRouter `usage.cost`), else catalog prices; until the catalog (#75) there are no prices, so other providers count 0 cost. User counters use the same broadcast instead of the `Ket.Shard` owner + Cachex mirror (a `shortcut:` in the code); conversation counters are #78; the rolling 1-minute rpm/tpm is #82. Interfaces: `Spend.add/5`, `Spend.current/4` (`at:`, `wait:`), `Spend.value/1`, `Spend.ctx_view/2` (the `ctx.spending` / `ctx.user.spending` map for #76). Ops `ai_spend.current` (env, or one of `user_id`/`key_id`/`alias_id`; windows with `window_start` and the project `timezone`) and `ai_spend.query` (`period` any unit, default day; `from`/`to`, default 30 periods; `group_by` key/user/alias/model/provider; minute periods ≤ 1 day from raw rows, others from `ai_spend_15m`).
- As built (Milestone D, #165, §25.4 on master): **zero-completion insurance** is `Ket.AI.Cost.charge/3`: a request whose final status is `ok`, `error` or `upstream_error` with 0 output tokens costs 0 and adds a request but no tokens to every spend counter and rollup; `ai_requests.provider_cost_micros` keeps the price and `insured` marks it (a client abort is never insured). Costs now use the catalog prices of the target (`Ket.AI.Cost.prices/3` reads the env snapshot, project overrides merged), so non-OpenRouter providers no longer count 0. **App attribution**: `ket-app`, else `X-Title`, else the host of `HTTP-Referer` (or a browser's `Referer`), ≤ 128 bytes, lands in `ai_requests.app`, a fifth live counter scope `app` and a new last sorting-key column `app` of `ai_spend_15m` / `ai_spend_daily` (CH migration 0165 recreates both MVs; their token sums skip insured rows). **`usage: {include: true}`** (always for `sk`): `cost`, `is_byok`, `cost_details{upstream_inference_cost, upstream_inference_prompt_cost, upstream_inference_completions_cost}`, `cache_discount` (USD) and `ket_insured` are spliced into the body's usage object without re-encoding; streams end with a usage event (OpenAI chat: an empty-`choices` chunk before `data: [DONE]`, which is held back; Gemini: a `usageMetadata`-only chunk; Anthropic and Responses: `event: ket.usage`). The `usage` field is not forwarded to non-OpenRouter providers. **Endpoint stats** come from the `ai_requests` rows (5-minute buckets, 30 days; uptime = mean per-bucket success share, provider errors count, client aborts do not), so requests logged at level `none` are not in them; latency is TTFT like OpenRouter's, throughput is output tokens per second of generation; health `status` is 0 / -1 degraded / -2 half-open / -3 open. Incidents are breaker-open periods kept per node (last 20 per target, a `shortcut:`). `GET /ai/v1/generation` answers `sk` keys for any request of the env and `vk` keys for their own (404 otherwise, also until the row is written).

### 10.2 Budgets **[added]**

`ai_budgets` rows hold:
- `scope` (env|key|user|alias|cohort) and `scope_id` (null = every user)
- `period` (any `WindowUnit`, 01 §4.9: minute, hour, day, week, month, year)
- `limit_cost_micros` / `limit_tokens`
- `action`: `block` (402 `budget_exceeded`) | `downgrade:<alias>` (route rewrite) | `notify`
- `alert_thresholds` [50, 80, 100], delivered through Alerts/Webhooks (§22)

The check is `Ket.AI.Budgets.check/2` (≤ 10 µs): all applicable budgets are precompiled per env in the snapshot.

Modes:
- `soft` (default): check the current total < limit before the request. Overshoot ≤ in-flight requests' cost + 1 s.
- `strict` (per key): reserve `est_input × price_input + max_tokens × price_output` atomically (`update_counter` with a threshold) on the **local** node share (limit ÷ `ai` node count, rebalanced every 10 s from gossip), then release the difference at the end.
- As built (Milestone D, #82): `Ket.AI.Budgets.admit/2` reads the compiled budgets from the AI snapshot (`limits`, `Ket.AI.Budgets.compile/1`; every write flushes it on all nodes) and the live counters through `Ket.AI.Spend.window/5`. Budget rows also have `name` and `enabled`. Scopes measure: `env` the env counter; `key`/`user` that id's counter, with NULL `scope_id` = each key or user on its own (a `user` scope_id may be the app user id or the `usr_` id); `alias` the alias counter (by `mdl_` id or slug; counts once #75 sets `alias_id`); `cohort` (`coh_` id) = each member user on their own, membership cached 60 s per node and looked up in the background (`Ket.Cohorts.member?/5`), so the first request of an unknown member is not checked. Limits are checked as `spent >= limit` before the request (soft). `downgrade:<model>` takes any model name the proxy resolves (alias or `<provider>/<model>`), is answered with `ket-route-reason: budget`, skips the key's model allowlist, and a request already on that model passes. Strict mode works on any scope: the request reserves its worst case (`Ket.AI.Budgets.estimate/2`: input estimate + `max_tokens`/`max_completion_tokens`/`max_output_tokens`/`maxOutputTokens`, else 4,096; cost from `Ket.AI.Cost` prices, 0 until #75) and fits when `reserved ≤ (limit − spent) ÷ ai nodes`; the node count is refreshed every 10 s from `Ket.Cluster.members(:ai)`; reservations are released in an `after`. Alerts: `Ket.AI.Budgets.after_request/2` (from `Ket.AI.Observe.record/1`) sends the webhook event `ai.budget.threshold` (in the `Ket.Webhooks` catalog) once per budget, measured id, window and threshold (an ETS mark per node, an Oban `unique` key across nodes) and telemetry `[:ket, :ai, :budget, :threshold]`. A rejected request is still recorded (status `error`, code `budget_exceeded`, 0 attempts).
- As built (review D, #82): the output part of the estimate is clamped to 131,072 tokens (32,768 for a `vk`, an untrusted caller) so a client `max_tokens` cannot reserve a shared limit away (a per-model cap comes with the #75 catalog). Alert marks and a per-budget, per-window alert count live until the window ends; at most 1,000 alerts per budget and window. Stale cohort entries are served (and refreshed in the background) for an hour before the sweep drops them.

### 10.3 Rate limits

- `rpm`, `tpm` (input estimate at admission, corrected after) and `concurrency` per key, user or env.
- Token bucket in ETS per node with limit ÷ node count (01 §7.4). It is global via Valkey (`GCRA` Lua script, one round trip, ~0.3 ms) when `KET_VALKEY_URL` is set and the env opts in.
- Concurrency: an ETS counter incremented on admission and decremented in an `after` block. A crashed request process is covered by a monitor in `Ket.AI.Budgets.Concurrency`, which owns a `{pid, key}` ETS bag.
- Rejection: `429 rate_limited` with `retry-after` and `ratelimit-*` headers.
- As built (Milestone D, #82): `ai_rate_limits` rows (`rtl_`, with `name` and `enabled`; NULL `scope_id` = each key or user on its own). rpm and tpm are a sliding-window counter per node (this minute's bucket plus the previous one weighted by how much of it is still inside the last 60 s; `update_counter`, no lock), limit = ⌈limit ÷ ai nodes⌉; a lone request larger than the whole tpm limit passes an empty window. tpm takes the same estimate as strict budgets at admission and `settle/2` corrects the bucket to the real tokens. `global: true` runs a GCRA Lua script in Valkey (`Ket.AI.Budgets.Global`, Redix, server clock, 50 ms timeout) when `KET_VALKEY_URL` is set, and falls back to the node share when Valkey is unset or does not answer; the env opt-in is the per-row `global` flag. Concurrency is the ETS counter plus the `{pid, key}` bag owned by `Ket.AI.Budgets.Concurrency` (monitor per holder). Successful responses carry `ratelimit-limit`/`-remaining`/`-reset` of the limit with the least left; rejections add `retry-after` (seconds to the end of the minute). Budgets are checked before rate limits; `count_tokens` requests skip both.
- As built (review D, #82): a key's own limits are checked first, and a rejected request gives back every rpm/tpm it already took (local and Valkey), so a flooding key does not drain the shared limits. `settle/2` also corrects `global` tpm in Valkey, and a `global` cost is clamped to the limit (a lone request larger than the limit passes an empty window, as locally).

### 10.4 Virtual keys

`ket_vk_` (01 §4.3) with `ai_virtual_key_settings`:
- `allowed_aliases`, `allow_raw_models=false` (when true, the key may also use models with direct access on, §2.2)
- `budget_id`, `rate_limits`
- `allowed_origins` (for browser use, enables CORS on `/ai/*`)
- `require_user_token` (default true when origins are set), `bound_user_id` (optional)

For client-side use the browser sends `ket-user-token` (§2.2), minted by the customer backend through `@ket/js` server helper `ket.ai.mintUserToken(userId, {ttl})`.

As built (Milestone D, #82): `ai_virtual_key_settings` also has `env_id`, `rate_limits` (`{rpm, tpm, concurrency}` of the key alone, applied like a `key` rate limit) and `callback_hosts` (hosts, or `*.example.com`, the key may name in `callback_url`; `Ket.AI.Budgets.callback_allowed?/2` accepts only `https` URLs on those hosts, the delivery still goes through `Ket.Egress`; this opens §24.8 open question 3, wired in when the video endpoint lands). `allowed_aliases` is a list of model names: alias slugs and also exact `<provider>/<model>` names; an empty `model` is checked as `default`. A `vk` request with an `Origin` header is refused (`403`) unless the origin is in `allowed_origins` (`*` allowed); then CORS answers with that origin (`vary: origin`) instead of `*` (preflights carry no key and stay `*`). With `require_user_token` (default: on when origins are set) a request without a valid `ket-user-token` is `401`; the token's `sub` becomes the request's user and a different `ket-user-id` is `403`. `bound_user_id` makes every request that user (`403` for another `ket-user-id` or token). `budget_id` names a budget of the env that is enforced on the key's requests, measured on its own scope (a `key` budget naming another key shares that key's budget). `GET /ai/v1/models` lists for a `vk` the direct names it may use. A key without a settings row may use no model. Ops `ai_virtual_keys.create` (returns the token once) / `get` / `list` / `update` / `revoke` (`keys:read` / `keys:write`). `identity_verified` on the request row waits for the column (not in `ai_requests` yet).
As built (review D, #82): only the `ket-user-id` header is checked against the token `sub` or `bound_user_id`; body ids (`user`, `safety_identifier`, `metadata.user_id`) lose to them instead of refusing. An update that gives a key its first origins turns `require_user_token` on unless it is sent. The update Ops of budgets, rate limits and virtual keys clear a nullable field sent as an explicit `null` (`Ket.Op.nulls/2`).

Decided
- `ctx.spending` = environment; `ctx.user.spending` = that user (OD-04). The owner's `ctx.spending.month.tokens > ctx.config.tokenSpendingWarn` is therefore an environment-wide guard.
- Budget enforcement ships in v1 with the counters (OD-56).

Risks
- Soft budgets overshoot under burst concurrency, for example 500 concurrent long generations. Strict mode exists, and docs must state the bound.

---

## 11. Provider credentials

- Every provider uses the install's own credentials (there are no Ket-managed or resold keys, R-1; OD-58 moot). The `apiKey` of a **project-level** provider (§4.1) is **a project secret** in the sense of 03 §11: `Ket.Secrets` rows `secrets` / `secret_values` with `Ket.Vault` envelope encryption (keyring `KET_ENCRYPTION_KEYS` by default, KMS/Vault optional, OD-25; 01 §13). Creating a provider with an `apiKey` creates (or rotates) the secret `ai_provider_<slug>_key` and stores its id in `ai_providers.api_key_secret_id`; the value is per environment, so staging and production use different keys behind one provider row. An existing project secret can be referenced instead (`api_key_secret_id`) so one key can serve several providers. The `apiKey` of an **org-level** provider is an **org secret** (03 §11: a `secrets` row with `org_id` set and `project_id` NULL, one `secret_values` row with `env_id` NULL), named `ai_provider_<slug>_key`; it has no per-env values, so every project and env uses the same key unless it overrides the provider with its own project provider of the same slug. Org secrets are readable only by the AI snapshot loader and by `secrets:reveal` at org scope; project members cannot read or replace them.
- As built (Milestone D, #138): org secrets are `Ket.Secrets.create_org/4`, `get_org/2`, `rotate_org/5`, `delete_org/2`, `org_value/2` (unique name per org; no Op of their own, the provider Ops own them). `api_key` sets every environment the provider serves (or the target `env_id`), `api_keys` takes `{env_id: key}`, `api_key_secret` reuses a project secret, `remove_key` makes the row keyless. Delete erases the `ai_provider_<slug>_key` secret Ket created unless another live provider uses it. `ai_providers.test` needs `ai:admin`, takes `env_id` for a project provider with a key, goes through `Ket.Egress` with private ranges allowed (loopback/metadata only via `config :ket, Ket.AI, allow_hosts:`), and probes openai `GET /models`, openrouter `GET /key` **[verify]** (its models list is public, so it would not check the key), anthropic `GET /v1/models`, google `GET /v1beta/models`, custom the base URL; `settings.probe_path` overrides. It returns `{ok, status, latency_ms, error}` only.
- The key is write-only through the API: `ai.providers.get` returns `has_key` and the secret `fingerprint`, never the value. `secrets:reveal` applies to it like any secret (audited, excluded from agent tools). Op `ai.providers.test` makes a cheap call (models list, `health_probe/1`) and returns status and latency only.
- Scope (R-8, owner: "Org-level + project"): a provider is owned by the org (`project_id` NULL, usable by every project of the org) or by a project (like model aliases, §6.2). `ai_providers.env_id` is NULL for "every environment of the project" or set to restrict a project provider to one environment; org providers have no env restriction. A project can override an org provider (same slug, project wins) or disable it for itself (`ai_provider_disables`, whole project or one env).
- Precedence: alias targets name an explicit `prv_` id, so there is no implicit precedence. `provider/model` direct access resolves the `slug` in the env: project provider, then org provider (§4.1 Resolution).
- Permissions and audit: writing a project provider needs `ai:admin` at project scope; writing an org provider (create, update, delete, key rotation) needs `ai:admin` **granted at org scope** (the org `owner` and `admin` roles, or a custom org role; a project role grant does not count). No new permission (01 §4.5). Disabling or overriding an org provider for one project needs only project-scope `ai:admin`. Every write is audited by the Op runner (01 §4.5) with `org_id`, and `project_id` when set; the entry of an org provider write shows in `/:org/settings/audit`. Reads (`ai:read`) of an org provider are allowed to every member who can read AI in some project of the org, and never return the key.
- The AI snapshot loader decrypts the secret value for the env once per load (§4.3). Rotation (`secrets.rotate`) bumps the snapshot version, and the new key is used by the next attempt.

Risks
- One key secret shared across environments means staging traffic counts against production's provider rate limits. Mitigation: per-env secret values by default, and the dashboard warns when the same fingerprint is set in production and a non-production environment.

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

As built (Milestone D, #79): `Ket.AI.LogLevel.resolve/5` in `Ket.AI.Observe.record/1`, which the proxy calls once per request after the response (spend counters are updated at every level, `none` writes no row). The env setting lives in the env `settings` JSON under `"ai"` (`log_level`, `body_retention_days`, `redact_patterns`), read through the env AI snapshot, Ops `ai_settings.get/update` (`ai:read` / `ai:admin`, `:production` confirm; the other §17.1 keys arrive with the issues that use them). **[added]** The consent state can come with the request: `ket-consent` / `x-ket-consent` (the 02 wire bitmask: PRESENT bit 14 set and `ai_logging` bit 4 clear caps at `metadata`, it can never raise). The `$ai_logging_opt_out` user property, and `$is_child` (06 §5.11), are checked by the writer off the hot path, batched per flush against `user_properties` for the user derived from `ket-user-id` (or OA `user`/`safety_identifier`, AN `metadata.user_id`); a failed lookup drops the bodies (fail closed) and the row says `metadata`/`opt_out`. shortcut: the derived id is checked, not its canonical merge target. The stored consent state per user (§22 Compliance query) does not exist yet, so only the header carries consent. The script effect `ctx.logMode` is the `script_log_mode` input of `record/1`, wired by the hooks (#76). The capture buffer is `Ket.AI.Capture` (memory to 256 KB, then a spool file, capped at `max_body_bytes`).

Added (Milestone F, OXU-344): `ai_settings.get/update` also carry the env's media and file settings, so the dashboard AI settings page edits them in one place: `store_media`, `media_retention_days`, `media_max_bytes` (§24.8), `files_retention_days` (§25.6, `0` on update = kept until deleted, read back as null) and `video_job_ttl_min` (§24.4, 1..10080). Their stored keys under `settings.ai` and defaults are unchanged.

### 12.2 Bodies

- **Binary media is never stored inline** (§24.8). Base64 image/audio/video values inside JSON, multipart file parts and raw audio responses are replaced in the stored body by `{"$media": {"mime", "bytes", "sha256", "ref"?}}` before redaction and compression; `ref` is set only when media storage is on (`ai_store_media`, default off). The redactor runs on the remaining JSON strings as usual.
- Captured in the request process: the request is the raw bytes; the response is the capture buffer (§3.3) or the full non-stream body. `Ket.AI.Observe.BodyWriter` (pool of 4 per node, bounded mailbox, shed with counter `ket_ai_body_dropped_total`) redacts, compresses (zstd level 3), and writes:
  - ≤ 64 KB per side → CH `ai_bodies` row via the WAL
  - larger → `Ket.Storage` key `org/prj/env/ai-bodies/yyyy/mm/air_….zst`, with the ref in the row
- Raw SSE is stored as-is. The dashboard reconstructs text, tool calls and reasoning with the same `Translate.Stream` decoder (Op `ai.requests.get_body`). With `pii:read` the stored (redacted) body is returned; without it every string value is masked to `[MASKED n chars]` while structure, roles, tool names and lengths stay visible (OD-26).
- As built (Milestone D, #79): `Ket.AI.Observe.Writer` is one GenServer per `ai` node (rows by cast, a flush every 1 s or 5,000 rows) that prepares bodies on up to 4 tasks per flush instead of a pool of 4 processes; overload drops bodies first (telemetry `[:ket, :ai, :observe, :dropped]`, table `ai_bodies`, = `ket_ai_body_dropped_total`). It writes CH directly as RowBinary like the script observability writer, not through the ingest WAL. The 64 KB limit is on the **compressed** side; each side is decided alone, so `ai_bodies` carries `request_ref` / `response_ref` (object keys `org/prj/env/ai-bodies/yyyy/mm/air_…-req.zst` / `-resp.zst`) and `ai_requests.body_key` is `ch` whenever an `ai_bodies` row exists. SSE is stored with every `data:` payload redacted and re-encoded (other lines kept); media placeholders run on every decoded payload. Ops `ai_requests.list/get` (filters, keyset paging, `app_user_id` null without `pii:read`) and `ai_requests.get_body` (`audit_read`; SSE returned as text, the `Translate.Stream` reconstruction arrives with #74). Retention: rows with an object ref outlive `body_retention_days` by 3 days in the TTL so the daily `Ket.AI.Jobs.PruneBodies` (03:41 UTC) still finds the keys; it deletes the objects and those rows. DSR: `Ket.AI.Observe.forget_user/3` deletes the objects, then the `ai_bodies` and `ai_requests` rows (for the Compliance DSR runner).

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
- As built (Milestone D, #79): labels `SECRET`, `EMAIL`, `IBAN`, `CARD`, `SSN`, `IP`, `PHONE` and the custom pattern's `name` (default `CUSTOM`), in that order. Phone is `+` with 9..15 digits, or the `(ddd) ddd-dddd` shape (bare digit runs such as timestamps are not phones); SSN is the dashed form only. Every regex runs with a PCRE match limit (Erlang `:re` `match_limit`), which is the timeout guard; custom patterns (≤ 20, ≤ 200 chars, no backreferences, lookaround or other `(?…)` groups except `(?:` and `(?i)`) are validated by `ai_settings.update` and compiled into the env snapshot. Media placeholders cover data URLs, base64 values ≥ 256 chars under `data`/`b64_json`/`bytes`/`audio` (mime from a sibling `media_type`/`mime_type`/`mimeType`/`format`) and `embedding` vectors (≥ 16 numbers). Masking keeps `role`, `type`, `name` (not beside a `role`: that is a participant name), `model`, ids, finish reasons and mime fields.
- Redaction applies to **stored** bodies. Upstream redaction (sending redacted prompts to the provider) is a guardrail action (§14).
- Retention: env `ai_body_retention_days` (default 30) via the CH TTL on `ai_bodies` and an object-storage lifecycle job. Metadata rows follow env `retention_days`.
- DSR: `Ket.Compliance` deletes by `user_id` using `ALTER TABLE … DELETE` / lightweight delete on `ai_requests`, `ai_bodies` and `ai_satisfaction_estimates`, deletes object keys listed in the rows, and deletes `ai_conversations` rows.

Decided
- Default `metadata`, admin-configurable per env, overridable per request from scripts (`ctx.logMode`) and `sk` callers (OD-55).

Risks
- Regex PII detection has false negatives (names, addresses). Docs must not claim completeness. NER/LLM detection is later.

---

## 13. User message satisfaction estimation

Goal: for each assistant message `msg_`, predict the feedback the user would give (positive or negative, mapped to the project's configurable sentiment options, 06 §3.6) **before** they give any. The prediction updates as interaction signals arrive, and quality is measured against explicit feedback.

### 13.1 Signals

| Signal | Source | Event / field | Polarity prior |
|---|---|---|---|
| thumbs up/down (lowest/highest-score configured option), sentiment option, rating, comment | SDK | `$ai_interaction{signal:"thumbs", value:"up"\|"down"}`, `{signal:"rating", value:4}`, `{signal:"sentiment", value:"<option value>"}` | label (never a feature) |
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

Prefilled feedback **[added]**: `<AIFeedback messageId prediction={…} />` (in `@ket/react`) pre-selects the configured option nearest the predicted score (`predictedValue`). Estimates are readable with a secret key only (OD-60), never with `pk`/`vk`, so the app's backend fetches the estimate (Op `ai.satisfaction.get_estimates`, REST with `sk`) and passes `{predictedValue, predictedRating, confidence}` to the widget. Copy is shown as a question ("Was this not helpful?"), never as a recorded answer.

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
- **Learned per project**: L2-regularized logistic regression with `Scholar.Linear.LogisticRegression` (elixir-nx/scholar) **[verify current API]**. Training data: messages with an explicit sentiment, thumbs or rating label in the last 90 days; labels are binarised by stored `sentiment_score` (≥ 0.5 positive), so changing the option set does not invalidate history. Label features are excluded from inputs. It trains when there are ≥ 500 labels with ≥ 50 per class, otherwise the project uses the heuristic. Nightly `Jobs.Train` runs; a model version `stm_` is stored in `ai_satisfaction_models` (coefficients JSON ≤ 4 KB). Inference is a dot product (≤ 5 µs).
- **LLM judge (opt-in, OD-60)** at sample rate `judge_sample` (default 0; an admin turns it on per env, Op `ai.satisfaction.settings`). It sends end-user content to another model, so it is off until enabled. Alias `ket.judge` receives (last user message, assistant output, next user message) and returns `{satisfaction: 1..5, reasons[]}` as structured output. Bodies are required; when the log level forbids bodies the judge is disabled. The result is a feature and also a weak label (weight 0.3).

Output (`ai_satisfaction_estimates`): `score` (P(positive) 0–1), `predicted_value` (the configured sentiment option, 06 §3.6, whose `score` is nearest the calibrated score), `predicted_rating` (legacy 1–5 view, `round(1 + 4×score)`, kept for the evaluation metrics), `confidence` (0–1 = 1 − normalized entropy × coverage of signals), `top_factors` (top 3 feature contributions), `model_version`, `stage`.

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

**As built (Milestone D, #81).**
- Modules: `Ket.AI.Satisfaction` (pure: features, `heuristic-1`, scoring, option mapping, follow-up detection), `.Estimator` (stages), `.Writer` (request side, one per `ai` node), `.Store` (CH), `.Learn` (learned model, metrics, gate), `.Judge`, `.Settings`; jobs `Ket.AI.Satisfaction.Jobs.Estimate`, `.Sweep` (every minute), `.Train` (03:17), `.Evaluate` (03:47), all on `ai_async: 10`. User guide: `docs/guides/ai-satisfaction.md` (signals, weights, stages, gate, widget).
- Provisional: the proxy hands each finished conversation request to the writer (a cast after the response), which scores it there (not on the request process) and batches rows every 1 s. Only the follow-up detection runs on the request path of the next request: regenerate (same message count and the same last user message, by an 8-byte hash kept in the conversation entry as `last_user_hash`), edit (same count, different hash), trigram Jaccard on ≤ 1 KB per message (shortcut: 1 KB, not 4 KB, keeps it near 100 µs), negativity and gratitude lexicons (en plus a few de/fr/es/it/pt words), `gap_ms`. The numbers are also in the `[:ket, :ai, :request]` telemetry as `followup_features` (the `ai_requests.followup_features` column of #79).
- Window close: the next request enqueues one `Jobs.Estimate` per env per writer flush (≤ 200 messages each, +10 s), so jobs are batched, not one per `msg_`; the time close (10 min + 10 s) and late updates are `Jobs.Sweep`, which estimates inline. Re-running any of them is harmless (a message without new input is skipped). The session-end close is covered by the 10-minute close (no separate path).
- `ai_satisfaction_estimates` (CH 0081): `message_id`/`conversation_id` are the `msg_`/`cnv_` text ids (they join with `$ai_interaction` props and `ai_requests`), sort-key UUIDs use the zero sentinel, partitioned by message time so every version of a message replaces in one partition. Added columns: `project_id`, `msg_ts`, `features` (raw numbers), `label`/`label_weight`, `judge`, `updates`. Retention 400 days.
- Learned model: L2 logistic regression (λ = 1) by Newton–Raphson over distinct input vectors in plain Elixir instead of Scholar (no Nx for ~17 inputs). `ai_satisfaction_models.kind` is `logistic`, or `heuristic` for the row that keeps a heuristic project's evaluation history (never promoted). The gate also refuses a holdout under 20 labels (`holdout_too_small`).
- Confidence: `(1 − 0.5^k) × (1 − H₂(score))`, `k` the inputs with |contribution| ≥ 0.1; `top_factors` the 3 largest |weight × input|.
- Judge: alias `ket.judge` is now reserved (kind `chat`, virtual until written); unmapped it uses `Ket.AI.Catalog.cheapest_structured/2` (cheapest priced chat model with `json_schema`). The judge's texts come from the next request's own messages (prompt, answer, follow-up), so it needs no stored bodies; requests with log mode `none`/`metadata` are not judged (shortcut: the env log level of #79 joins this check when merged). bench/mock-provider answers a `satisfaction` schema (`satisfaction` knob, default 4).
- Settings in the env `settings` JSON under `ai_satisfaction`: `enabled` (true), `judge_sample` (0), `confidence_threshold` (0.7). Ops (one-dot names): `ai_satisfaction.get_estimates`, `.summary` (07's `ai.satisfaction_summary`: by alias/model/day/stage/version, rating distribution, signal funnel, coverage, worst conversations), `.get_settings`, `.update_settings` (`ai:admin`, confirm on production), `.model_status`, `.retrain`, `.evaluate`.
- Hook `ai.satisfactionEstimated` runs on final and updated estimates; `SatisfactionContext` adds `messageId`, `stage`, `predictedValue`, `predictedRating`, `confidence`, `modelVersion`, `topFactors`, `explicitScore`.
- Widget: `<AIFeedback messageId conversationId prediction options minConfidence>` in `@ket/react` (a `fieldset`; the predicted option carries `data-predicted`; one `sentiment` signal on the user's pick) and `nearestOption` / `DEFAULT_SENTIMENT_OPTIONS` in `@ket/js/ai`.
- Not built yet (dependencies missing): `Ket.Feedback.upsert_estimated/2` and the effective `feedback_settings` option list (06 §3.6, #90; the built-in set is used meanwhile), guardrail and tool-error features (guardrails), the `$satisfaction` experiment metric source (#68/#69), consent/children gating of estimates (06 §5.11). Evaluated against `bench/fixtures/ai/satisfaction_labelled.json` (2,400 labelled messages, generator `satisfaction_labelled.py`): heuristic-1 AUC ≈ 0.82 on the 14-day holdout, the learned model passes the gate (ECE ≈ 0.047).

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

As built (#83): `Ket.AI.Guardrails`, `Ket.AI.Redact` (the §12.3 detectors, shared with #79's body logger), Ops `ai_guardrails.list/get/create/update/delete/reorder`. Rows also carry `name` and `stream_mode` (`flag` | `buffered`). `applies_to` is `{models: [requested names], keys: [key ids]}`; a model entry matches the requested name or the model a prompt resolved to. `pii` and `regex_deny` run at either stage on content strings only (roles, ids, tool names, media data skipped); `regex_deny` takes `patterns` + `case_insensitive` and runs with a PCRE match limit. `max_cost_micros` prices with `input_micros_per_mtok` / `output_micros_per_mtok` from the guardrail until the catalog (#77) supplies them; output is the request's `max_tokens` (default 1024). A post `redact` rewrites the response; pre placeholders are put back in non-streamed responses only. In `flag` stream mode a post `block` or `redact` becomes a flag; `buffered` holds the SSE bytes (up to `max_body_bytes`) and either sends them at once or answers `400 guardrail_blocked`. `route:<model>` (pre) re-resolves to that name and answers `ket-route-reason: guardrail`. Flags go to the telemetry row as `guardrail_flags` (guardrail ids). Moderation and prompt-injection checks are #167. Review fixes (#83): tool arguments (`input`/`args`/`arguments`) are checked whole, `data` is skipped only as base64/mime/audio media, `thinking`/`redacted_thinking`/`reasoning` blocks are left untouched (signatures); custom patterns fail closed (over 1 MB or past the match limit is a hit, redacted whole); the cache key keeps `stream_options.include_usage` and the forwarded `anthropic-version`/`anthropic-beta`, and a stream is cached only once its finish event arrived.

As built (#167, §25.8): `moderation` (pre or post) with `model` (default alias `ket-guard`) and `mode`: `classifier` (default; a chat model such as Llama Guard; an answer starting `unsafe`, `yes`, `flagged` or `injection`, or `{"flagged": true}`, is a hit) or `endpoint` (OpenAI-compatible `POST /moderations` of an `openai` / `openrouter` target; `flagged`, or with `categories` any listed score ≥ `threshold` 0.5). Pre scans every turn, post the assistant text (non-streamed, after the stream in `flag` mode, before it in `buffered` mode). `prompt_injection_heuristic` (pre): eleven weighted built-in rules (`Ket.AI.Guardrails.rules/0`: ignore-instructions, reveal-prompt, jailbreak personas, role markup, authority claims, encoded payloads, exfiltration, ...) plus custom `patterns` (`[regex | {pattern, weight}]`), summed over the turns of `roles` (default `user`, `tool`; system prompts are trusted), hit at `threshold` (0.8); an optional `classifier_model` is asked only when the rules stay below it. Both take `timeout_ms` (5000), `system_prompt` and `on_error` (`block`, the default, answers `guardrail_blocked` with `details.reason = "check_unavailable"` when the model call fails; `allow` passes). Model calls go through `Ket.AI.Internal` with `origin: ket_feature, purpose: guardrail`. Tested on the golden `bench/fixtures/ai/guardrails/attacks.json` (attacks, benign look-alikes, a classifier-only attack, unsafe and safe texts) against the mock's `guard=1` classifier and `/moderations`.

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
- As built (#83): `Ket.AI.Prompts`; Ops `ai_prompts.list/get/create/update/delete/create_version/list_versions/render/set_label/rollback_label/delete_label`. A version stores `model` as text (an alias slug or `<provider>/<model>`) instead of `alias_id`, since aliases are #75; `params` use OpenAI Chat names and are mapped per format (`max_tokens` → `max_output_tokens` / `maxOutputTokens`, `stop` → `stop_sequences` / `stopSequences`), and request fields win over them. Templates are `[{role, content}]` with `{{name}}` / `{{a.b}}`; `variables_schema` is the `Ket.Flags.Schema` subset and its `default`s fill missing variables. `cache_breakpoints` (≤ 4 template indexes) become `cache_control` for Anthropic Messages and for OpenRouter targets of OpenAI Chat; the editor warnings (a variable inside the cached prefix, an undeclared variable) are returned by create Ops. A label keeps `previous_version_id`, so `rollback_label` undoes the last move. Labelled versions are part of the env snapshot (no DB read on the hot path). The SDK read is `GET /ai/v1/prompts/<slug>?label=` (`sk` or `vk`, `ETag` = version id, `304` on `If-None-Match`); the `@ket/js` `ket.ai.prompts.get` wrapper is SDK work.
- As built (Milestone F, owner item 3k): **prompt types.** A prompt's `type` is chosen at creation (`ai_prompts.create` `type`, default `managed`): **managed** is everything above; **basic** is a plain versioned text snippet (`content`, at most 100 KB; stored as one system message with no model, variables, params or breakpoints) with the same version history, labels and rollback. Basic prompts have no model: `ket/prompt:<slug>` refuses them (`invalid_input`, `details.reason = "basic_prompt"`), and so does a label that still points at a basic version after a conversion.
  - **Templating.** A request includes a basic prompt by writing `%{ket:prompts:<ref>}` in system text, `<ref>` the slug or `prm_` id, optionally `@<label>` (this env's, default `production`) or `@<n>` (a version number; digits only, so all-digit labels cannot be named there). `%%{ket:prompts:` writes a literal `%{ket:prompts:`. Expanded only in system text: OpenAI Chat `system`/`developer` messages (string or text parts), Responses `instructions` and `system`/`developer` input items, Anthropic `system` (string or text blocks), Gemini `systemInstruction` parts; never user, assistant or tool messages, so end-user text cannot pull a prompt in. One pass (inserted text is not scanned again), at most 16 placeholders and 256 KB inserted per request. `Ket.AI.PromptTemplating`. An app that puts end-user text into a system message escapes it (`%{` → `%%{`) or sends `ket-templating: off`, else that user can include any basic prompt the key may use.
  - **Setting "AI request templating"** (project value, per-env override, `settings.ai.request_templating`, in the env AI snapshot): `off` (default: placeholders are sent as written), `on` (expanded; an unknown or managed prompt, a malformed placeholder or the limits fail the request with `invalid_input` and `details.reason` `templating_unknown` / `templating_managed` / `templating_invalid` / `templating_limit`), `reject` (a request whose system text has one fails, `templating_rejected`). Ops `ai_prompts.get_templating` / `ai_prompts.set_templating`; the dashboard's AI settings.
  - **Permissions.** An `sk` key may include any basic prompt of its env. A vk key only prompts its allowed models list as `ket/prompt:<slug>` (any label) or `ket/prompt:<slug>@<label>` (`model_not_allowed`, `templating_prompt_not_allowed`, also for unknown prompts so a vk cannot probe which exist); the same rule gates a vk's `GET /ai/v1/prompts/<slug>` of a basic prompt, which returns `type` and `content`.
  - **Pipeline position, caches and logging.** Expansion runs after routing (stages 1–7, presets) and before guardrails, the sticky prompt-cache key and the response cache key, so those see the expanded text and a label move never serves a stale cached answer. A provider cache marker on a system block (Anthropic `cache_control`, managed `cache_breakpoints`) keeps covering the expanded text; the expansion is deterministic per resolved version, so the prompt cache hits until a label moves (one miss). Labelled versions come from the env snapshot; `@<n>` reads the version from the database once and caches it per node for 60 s (versions are immutable; a deleted prompt may expand that long), a miss for 5 s. The request log stores the body as sent (expanded) and the route trace gets a `prompts` stage naming each `<slug>@v<n>`.
  - **Scripts** read any prompt with `ai.prompts.get(slug, {label | version, variables})` (bridge op `ai.prompts.get`, capability `ai: ["prompts"]`, the Op `ai_prompts.render`, which returns `content` for a basic prompt and no body), whatever the templating setting. R-27: a hook output cached by its deps must list a prompt read as a dependency keyed by the resolved version id, so a label move invalidates it; routing hooks run before expansion and never see the inserted text.
  - **Conversion.** `ai_prompts.update` `type` converts a prompt: the latest version is copied as the next version of the new type (to basic: system and developer messages joined; to managed: the text as one system message on the given `model`, required). Labels do not move; the output's `warnings` say what was dropped and which labels to move. The dashboard's prompt editor switches type at creation, shows a plain text editor with history and labels for basic prompts, and converts from the page menu behind a warning.

### 15.2 Playground (v1, OD-14)

- Dashboard page that calls Op `ai.playground.run` (actor = member; the same Op is callable over REST with `sk`, returning SSE, R-3). The Op calls `Ket.AI.Proxy.internal_call/3` with streaming over a Phoenix Channel `ai_playground:<run_id>`.
- Compares 1–4 targets side by side and shows cost, latency and cache usage.
- "Replay" loads a logged request (needs `pii:read` if it has bodies; masked bodies cannot be replayed). "Save as prompt version" and "Add to dataset" are available.
- Playground calls are rows with `origin='ket_feature', purpose='playground'` and count toward the env's spend and budgets.
- As built (#83): `Ket.AI.Playground` behind Op `ai_playground.run` (1–4 `targets`, `messages` or a managed `prompt {slug, label | version, variables}`, `params`, `run_id`). The Op runs the calls in parallel outside its write transaction and returns every result; each result is also broadcast on PubSub `ai_playground:<run_id>` (then `{:ai_playground_done, run_id}`) for the dashboard channel. Calls are non-streamed, each in a format its provider serves natively (OpenAI Chat first) until translation (#74) lets one format reach every target; guardrails do not run. "Replay" needs logged bodies (#79) and "Add to dataset" needs evals (#168); "Save as prompt version" is `ai_prompts.create_version`. The page itself is track F.
- As built (Milestone F, owner item 3e): the run topic is environment scoped, `ai_playground:<env_id>:<run_id>`, and `run_id` matches `^[A-Za-z0-9_-]{8,64}$`, so a run id of one environment is never followed from another. `ai_playground.run` takes `stream: true`: each target is streamed upstream (one healing retry on a rejected parameter, as non-streamed calls) and its text is broadcast as `{:ai_playground_delta, run_id, index, text}` on the same topic; results carry `index`, `request_id` (the call's AI request log row) and `ttft_ms`. The browser follows a run over SSE instead of a Phoenix Channel: Op `ai_playground.stream` (REST only, `GET …/ai/playground/runs/:run_id/stream`, `ai:write`; `KetWeb.PlaygroundStream`) sends `ready`, then `delta` / `result` / `done`; the page opens it with a run id it chose, starts the run after `ready`, and falls back to the plain call when the stream cannot open. The page: one column per target (a model picker over aliases and catalog models with per-member recents, up to 4), a multi-turn message editor (system plus user/assistant turns; "Continue" appends a reply as the assistant turn), the request parameters the chosen models' catalog capabilities support (temperature/top P with `sampling_params`, reasoning effort with `reasoning` and its levels, JSON output with `json_schema`; seed, stop and penalties behind "More"), streamed answers with latency, time to first token, tokens and cost, "Open in request log", save as a request preset (§25.1) or prompt version, and load a preset or a prompt version into the editor. "Replay" of a logged request stays open.

### 15.3 Evals (later)

- Datasets `dst_` (items: input messages, expected output, metadata; import from logged requests, CSV, JSONL).
- Evaluators: `exact`, `regex`, `json_schema`, `contains`, `llm_judge` (rubric, alias `ket.judge`), `script` (hook `ai.eval.score`, run on the test workerd pool so evals never load production).
- Runs `evr_` via Oban `ai_async` (concurrency per env 4). Results go to CH `ai_eval_results`.
- Online evals: a sampled share of production rows scored by evaluators asynchronously.
- An agent can run "evaluate prompt v3 vs v2 on dataset X" through Ops.
- As built (Milestone D, #168, promoted to v1 by R-22 §25.8): `Ket.AI.Evals`. Datasets `dst_` (project, slug) hold items `dsi_` (registered in 01 §4.2) with `input` `{messages?, variables?}`, `expected` text and `metadata`; added as JSON (`ai_eval_datasets.add_items`, 1000 per call, 100 000 per dataset, 64 KB per item) or imported from CSV (header row; unknown columns become prompt variables) or JSONL. Import from logged requests needs request bodies (#79) and is not built. Evaluators `evl_` (project): `exact`, `regex`, `contains` (share of values found), `json_schema` (`Ket.Flags.Schema` subset), `llm_judge` (a `classify` smartDecide call through `Ket.AI.Decide` with `alias` = the evaluator's `model`, default the new reserved decision alias `ket.judge`, which falls back to `ket.decider`'s targets while unmapped; `labels` `[{label, score}]`, `pass_threshold`), `script` (hook `ai.eval.score`, now v1 with result `EvalScore | undefined`; shortcut: it runs on the env's normal workerd pool until the runtime has a separate test pool). Runs `evr_` (env, Op `ai_eval_runs.create`) take 1–4 subjects (`{model}` or `{prompt, label | version, model?}`; presets wait for #162), evaluators, `params` and a required `cost_cap_micros`: job `Ket.AI.Jobs.EvalRun` (queue `ai_async`, 10 per node as 01 §7.5 lists, one attempt) scores (item, subject) pairs in batches of 4, reserving each pair's worst-case catalog cost (input bytes / 4, `max_tokens` or 1024 out, plus judge calls) so the run ends `capped` before passing the cap; subject calls go through `Ket.AI.Playground.complete/6` (`origin ket_feature`, `purpose eval`). The run row keeps progress, cost and `summary` (per subject index and evaluator: count, scored, passed, mean); per-pair rows go to CH `ai_eval_results` (`0168_ai_evals.sql`, 90-day TTL, not SQL-exposed), read by `ai_eval_results.list`. Online evals `evo_` (env: evaluators, `sample_rate`, optional `models` filter) are compiled into the env AI snapshot; the proxy samples served chat requests (never with log mode `none`/`metadata`, never cache hits) and after the response enqueues `Ket.AI.Jobs.OnlineEval` with the request text and response text (32 KB each), whose rows carry `online_eval_id` and the request id. `ai_evals.score` scores one output ad hoc. The dashboard pages (datasets, runs comparison, online eval charts) are track F. Review fixes: every subject call carries the output cap it reserved (`max_tokens` 1024 when the params set none); timed-out or crashed pairs count their reservation; the queued to running step is conditional and `Ket.AI.Jobs.EvalSweep` (every 10 min) fails `running` runs idle for 15 min (lost worker); online scoring runs on its own queue `ai_online` (4) and a backlog of 5 000 waiting jobs drops samples (`[:ket, :ai, :eval, :dropped]`, reason `backlog`); `ai_eval_results.list` masks online rows' `output` as `"[pii]"` without `pii:read`; the judge input keeps the judged output (sections cut to shares of 15 000 bytes).
- Added (Milestone F, owner item 3g, #362): dataset tools in `Ket.AI.Evals.Datasets`. **Hugging Face import**: `ai_eval_datasets.hf_preview` (env, `ai:write`, read risk) asks the dataset viewer API (`datasets-server.huggingface.co`: `/splits`, `/rows` with at most 100 rows a page and `num_rows_total`) for the configs and splits, the chosen split's columns and types, 5 sample rows (text cut at 2000 characters), the row count and a suggested column mapping (`messages`/`conversations` → messages, else `question`/`prompt`/`input`/... → input; `answer`/`output`/`expected`/... → expected; other scalar columns → metadata); default split test, then validation, then train. `ai_eval_datasets.hf_import` (env, long-running) takes `hf_dataset`, `config`, `split`, `mapping` `{input | messages | variables, expected?, metadata?}`, `limit` (1–10 000, default 1000), `offset`, `sample` `first` (rows in order) or `random` (a seeded sample of distinct rows past `offset`; `seed` is kept in the job) and `token_secret`: the name of a project secret whose value in this environment is a Hugging Face token (private and gated datasets, higher rate limits), read by the job and sent as `Authorization: Bearer` only to the two Hugging Face hosts. Using `token_secret` needs `secrets:read` as well (the value leaves the install). A `Ket.AI.Jobs.DatasetJob` (queue `ai_async`, one attempt) pages the rows, maps each (`messages` also takes ShareGPT `{from, value}`; non-text values are stored as JSON text; `metadata.hf_row` keeps the row index), skips rows that make no valid item and appends the rest (`source` `huggingface`); a 429 is retried twice. The dataset row carries the job (`job`: `kind`, `status` queued | running | done | failed, `total`, `done`, `added`, `skipped`, `error`, times; one job per dataset at a time, `conflict` `dataset_busy` otherwise; `Ket.AI.Jobs.EvalSweep` fails jobs whose row stopped moving for 15 minutes) and, after an import, its `origin` (`{kind: huggingface, dataset, config, split, public, url}`; `public` = the Hub's `/api/datasets/<id>` answered without a token says neither private nor gated). **Preprocess**: the new hook `dataset.preprocess` (03 §6.2; sync, no `.background`, fail-closed, 10 s / 60 s, `DatasetPreprocessContext` → `DatasetEntry[] | undefined`) gets a batch of 1–200 entries in the import format (`{id, input | messages, variables?, expected?, metadata?}`) and returns them mapped, filtered or split (`undefined` keeps the batch; an invalid entry stops the preprocess). `ai_eval_datasets.preprocess` (env) runs the hook of one deployed script (`script`): `dry_run` sends the first `sample` (1–200) items and returns them before and after without writing; otherwise it creates a new dataset (`target_slug`, default the next free `<slug>-vN`; `origin` `{kind: preprocess, from, from_slug, script}`) filled by a `DatasetJob` (`source` `preprocess`). The scratchpad loads a dataset as `utils.scratchpad.dataset(id)` (its first 200 entries in the same format) so a hook is written and tried there first. **Export**: `ai_eval_datasets.export` (project, `ai:read`, an audited read) writes the items in the import format as JSONL or CSV (`input, messages, variables, expected, metadata`) (a CSV cell starting with `=`, `+`, `-`, `@`, tab or CR gets a leading `'` against spreadsheet formula injection; the CSV import strips it) to `Ket.Storage` (`<org>/<prj>/project/eval-exports/...`) and returns a one-hour signed link; `format: huggingface` returns the source split's parquet files (`/parquet`) for a dataset imported from a public Hugging Face dataset. The dashboard's dataset page: Import (a file or Hugging Face, with the mapping editor), Preprocess (the hook of a deployed script, or the scratchpad with a prefilled template; dry-run diff, then apply into a new dataset), External preprocess (the download, example code in Python, TypeScript, Go and Rust that writes Ket's import format, and the upload of the result as a new dataset) and Delete in the `⋯` menu. A Ket-side parquet download is not built (no parquet writer in the server).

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

### 16.1 Direct inference from scripts (R-29)

`ctx.textModelInference(model, request)` and `ctx.embeddingModelInference(model, request)` (03 §7, bridge op `ai.inference`) and `ai.complete` (now a thin wrapper that builds a Chat Completions body and returns `{text, usage}`) all run `Ket.AI.Internal.infer(who, kind, body)`:

1. `who` = `%{org_id, env_id, origin: :script, purpose: <hook id>, script_version: scv, invocation_id: inv, user: <ctx.user id or nil>, deadline}`; the env's internal sk rights apply (aliases, or `<provider>/<model>` when direct access is on).
2. The body is validated as an OpenAI Chat Completions request (multimodal parts, `tools`/`tool_choice`, `response_format` with `json_schema`, sampling, `max_tokens`, `stop`, `seed`, `reasoning_effort`, …) or an embeddings request; `stream: true` is rejected (no streaming in v1).
3. Pipeline §7.1: stage 1 (resolve), 2 (env routing rules) and 4b (alias placeholder resolution, R-27) run; **stages 3, 3b and 4 and every AI script hook (`ai.conversation.*`, `ai.onRequest.*`, `ai.onResponse`) are skipped** for `origin: script`, so a hook that calls inference cannot re-enter itself; conversion hooks of a `custom` provider still run (they are the transport), and the bridge refuses `ai.inference` inside them. Then stages 5–7 (targets, ordering, attempts and fallbacks) as for any request.
4. Budgets and rate limits (§10) count the call against the env and, when the invocation has a user, that user (`ctx.user.spending`); guardrails (§14) run pre and post; translation (§5) drops or clamps unsupported params per §5.3 and the result lists them in `ket.droppedParams` / `ket.clampedParams`.
5. The response is the target's answer translated to the OpenAI `chat.completion` (or embeddings list) object, non-streamed, plus `ket` meta. The request is logged in `ai_requests` with `origin = 'script'`, `purpose` = the hook id, and the new columns `script_version` (UUID, zero when none) and `invocation_id`; bodies follow the env's log level (§12).
6. Timeouts come from the invocation deadline (03 §7 note); at the timeout the upstream call is cancelled and partial usage recorded (§3.5).

**As built (Milestone G, #218).** `KetWeb.AI.ScriptInference` serves the bridge ops `ai.inference` and `ai.complete` (`{model_alias, messages, params}` → `{text, usage}` in the script `Usage` shape, now live) by running the proxy's own lifecycle (`KetWeb.AI.Proxy.call/5`) in process on an in-memory conn, so every proxy stage (routing rules, 4b, budgets and rate limits, guardrails, translation, plugins, response cache, accounting) is the one apps get; `Ket.AI.Internal` stays the recorder of Ket's own feature calls. The caller is the env with `sk` rights and no key (`key_id` null: key-scoped limits do not apply), the invocation's app user is sent as `ket-user-id` (per-user budgets and `ctx.user.spending`), and the timeout is sent as `ket-timeout-ms`. `Ket.AI.Router` gives `origin: script` requests no conversation and no `ai.conversation.*` / `initialPickModel` hooks. The `ai_requests` row has `origin = 'script'`, `purpose` = the hook id and the new columns `script_version` / `invocation_id` (zero UUID otherwise; ClickHouse migration 0259); `ai_requests.list` filters by `origin: script` and `invocation_id`. `ket` meta: `requestId`, `model` (the serving alias or name), `provider` (`prv_`), `upstreamModel`, `costMicros` (the `ket-cost-micros` header), `droppedParams`, `clampedParams`, `warnings`. A provider error passed through maps by status (`429` → `rate_limited`, other `4xx` → `invalid_input` with `reason: "upstream_rejected"`, else `upstream_error`). Both ops are left out of the `ai.provider.*` op allowlists (refused with `reason: "recursion"`); in a hook with `deps` both are reads.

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
CREATE TABLE ai_providers (                            -- provider registry (R-8): data, not a vendor enum
  id                 uuid PRIMARY KEY,                 -- prv_
  org_id             uuid NOT NULL REFERENCES orgs(id),
  project_id         uuid REFERENCES projects(id),     -- owner column: NULL = org-level provider, set = project-level
  env_id             uuid REFERENCES environments(id), -- NULL = every env of the project; always NULL for org-level
  slug               text NOT NULL,                    -- direct-model prefix, no '/'
  name               text NOT NULL,
  base_url           text NOT NULL,
  api_type           text NOT NULL CHECK (api_type IN ('openrouter','anthropic','google','openai','custom')),
  api_key_secret_id  uuid REFERENCES secrets(id),      -- project secret (per-env values) or org secret (one value), 03 §11; NULL = keyless
  script_id          uuid REFERENCES scripts(id),      -- conversion script; REQUIRED when api_type = 'custom', NULL otherwise
  headers            jsonb NOT NULL DEFAULT '{}',      -- static extra headers; values may contain {{apiKey}}
  auth               text NOT NULL DEFAULT 'default' CHECK (auth IN ('default','none')),
  settings           jsonb NOT NULL DEFAULT '{}',      -- region, api_version, supports_responses, h2_ok, zdr, supports_stream, stream_batch_ms
  disabled_at        timestamp(6),
  inserted_at        timestamp(6) NOT NULL,
  updated_at         timestamp(6) NOT NULL,
  deleted_at         timestamp(6),
  CHECK ((api_type = 'custom') = (script_id IS NOT NULL)),
  CHECK (project_id IS NOT NULL OR (env_id IS NULL AND api_type <> 'custom'))   -- org-level: no env, no custom script (§4.1)
);
CREATE UNIQUE INDEX ai_providers_org_slug ON ai_providers (org_id, slug) WHERE project_id IS NULL AND deleted_at IS NULL;
CREATE UNIQUE INDEX ai_providers_project_slug ON ai_providers (project_id, slug) WHERE project_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX ai_providers_env ON ai_providers (env_id);

CREATE TABLE ai_provider_disables (                    -- a project turns an org provider off for itself (§4.1)
  project_id  uuid NOT NULL REFERENCES projects(id),
  provider_id uuid NOT NULL REFERENCES ai_providers(id),   -- must be an org-level provider of the project's org
  env_id      uuid REFERENCES environments(id),            -- NULL = every env of the project
  inserted_at timestamp(6) NOT NULL,
  UNIQUE NULLS NOT DISTINCT (project_id, provider_id, env_id)
);

CREATE TABLE ai_jobs (                                 -- long-running generations (video, §24.4)
  id                uuid PRIMARY KEY,                  -- air_ (same id as the request row)
  env_id            uuid NOT NULL REFERENCES environments(id),
  key_id            uuid NOT NULL,
  user_id           uuid,
  provider_id       uuid NOT NULL REFERENCES ai_providers(id),
  kind              text NOT NULL,                     -- 'video'
  upstream_model    text NOT NULL,
  upstream_job_id   text,                              -- provider's job id (NULL until submit returns)
  status            text NOT NULL,                     -- queued|in_progress|completed|failed|cancelled|expired
  params            jsonb NOT NULL,                    -- redacted request params (no media)
  callback_url      text,                              -- client webhook; SSRF-guarded on delivery
  est_cost_micros   bigint NOT NULL DEFAULT 0,         -- reserved against budgets at submit
  cost_micros       bigint,                            -- set at the terminal state
  usage             jsonb,                             -- {video_seconds, …}
  outputs           jsonb NOT NULL DEFAULT '[]',       -- [{index, mime, bytes, ref?}] ref = Ket.Storage key when ai_store_media
  error             jsonb,
  next_poll_at      timestamp(6),
  expires_at        timestamp(6) NOT NULL,
  inserted_at       timestamp(6) NOT NULL,
  updated_at        timestamp(6) NOT NULL
);
CREATE INDEX ai_jobs_poll ON ai_jobs (next_poll_at) WHERE status IN ('queued','in_progress');

CREATE TABLE ai_model_aliases (
  id                uuid PRIMARY KEY,                  -- mdl_
  project_id        uuid NOT NULL REFERENCES projects(id),
  slug              text NOT NULL,
  kind              text NOT NULL DEFAULT 'chat' CHECK (kind IN ('chat','embedding','rerank','image','video','tts','stt','decision')),   -- §24.1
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
  provider_id     uuid NOT NULL REFERENCES ai_providers(id),
  upstream_model  text NOT NULL,
  on_client_abort jsonb NOT NULL DEFAULT '"cancel"',
  updated_at      timestamp(6) NOT NULL,
  PRIMARY KEY (env_id, provider_id, upstream_model)    -- row present = direct access on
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
  period             text NOT NULL CHECK (period IN ('minute','hour','day','week','month','year')),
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
  project_id    uuid NOT NULL REFERENCES projects(id),
  provider_id   uuid NOT NULL REFERENCES ai_providers(id),
  upstream_model text NOT NULL,
  data          jsonb NOT NULL,                        -- kind, price/capability overrides (a model not in the shipped catalog, e.g. on a custom provider, is declared here)
  updated_at    timestamp(6) NOT NULL,
  PRIMARY KEY (project_id, provider_id, upstream_model)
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
  origin               LowCardinality(String),          -- 'app'|'ket_agent'|'ket_feature'|'script' (R-29); customer dashboards filter origin='app' by default
  purpose              LowCardinality(String),          -- sub-field: app→'' ; ket_feature→'decision'|'judge'|'playground'|'eval'|'guardrail'|'digest'; ket_agent→'smart'|'fast' (OD-66, 07); script→ the hook id (R-29)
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
  provider_id          UUID,
  api_type             LowCardinality(String),          -- adapter that served it
  model_kind           LowCardinality(String),          -- chat|embedding|rerank|image|video|tts|stt|decision (§24.1)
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
  units_images         UInt32,                          -- non-token units (§24.1); 0 when not applicable
  units_audio_s_in     Float32,
  units_audio_s_out    Float32,
  units_video_s        Float32,
  units_chars          UInt32,
  units_search         UInt32,
  media_bytes_out      UInt64,                          -- generated media size (never stored inline, §12.2)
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
ORDER BY (env_id, toDate(ts), provider_id, upstream_model, ts, request_id)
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
  provider_id UUID, upstream_model LowCardinality(String), key_id UUID, user_id Nullable(UUID),
  est_input_tokens UInt32, phase LowCardinality(String) )            -- 'start'|'end'
ENGINE = {engine} PARTITION BY toDate(ts) ORDER BY (env_id, request_id, phase) TTL toDateTime(ts) + INTERVAL 2 DAY;

CREATE TABLE IF NOT EXISTS ket.ai_spend_daily {on_cluster}
( env_id UUID, day Date, key_id UUID, user_id UUID, alias_id UUID,      -- zero UUID = none (OD-65)
  provider_id UUID, model_kind LowCardinality(String), upstream_model LowCardinality(String),
  requests SimpleAggregateFunction(sum, UInt64), tokens SimpleAggregateFunction(sum, UInt64),
  cost_micros SimpleAggregateFunction(sum, UInt64), cache_read SimpleAggregateFunction(sum, UInt64),
  saved_micros SimpleAggregateFunction(sum, UInt64) )
ENGINE = {aggregating_engine} PARTITION BY toYYYYMM(day)
ORDER BY (env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model);
CREATE MATERIALIZED VIEW IF NOT EXISTS ket.ai_spend_daily_mv {on_cluster} TO ket.ai_spend_daily AS
SELECT env_id, toDate(ts) AS day, key_id,
       ifNull(user_id, toUUID('00000000-0000-0000-0000-000000000000')) AS user_id,
       ifNull(alias_id, toUUID('00000000-0000-0000-0000-000000000000')) AS alias_id,
       provider_id, model_kind, upstream_model,
       count() AS requests, sum(tokens_input + tokens_output + tokens_cache_read) AS tokens,
       sum(cost_micros) AS cost_micros, sum(tokens_cache_read) AS cache_read, sum(saved_micros) AS saved_micros
FROM ket.ai_requests GROUP BY env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model;

CREATE TABLE IF NOT EXISTS ket.ai_satisfaction_estimates {on_cluster}
( env_id UUID, ts DateTime64(3,'UTC'), message_id UUID, conversation_id Nullable(UUID), user_id Nullable(UUID),
  alias_id Nullable(UUID), upstream_model LowCardinality(String),
  stage LowCardinality(String), model_version String, score Float32, predicted_rating UInt8, predicted_value LowCardinality(String), confidence Float32,
  top_factors Map(LowCardinality(String), Float32), explicit_rating Nullable(UInt8), retention_days UInt16 )
ENGINE = {replacing_engine}(ts) PARTITION BY toYYYYMM(ts) ORDER BY (env_id, message_id)
TTL toDateTime(ts) + toIntervalDay(retention_days);
```

As built (Milestone D, #79, `priv/ch/migrations/0079_ai_logging.sql`): `ai_requests` already existed from the 0005 base DDL (02 §7.6) and is read by the SQL editor views, the live tail and exports, so it is extended with `ADD COLUMN` rather than recreated. The base columns keep their names: `uuid` = request id, `provider_connection_id` = provider id, `provider` = provider slug, `resolved_model` = upstream model, `virtual_key_id` = the key when it is a `vk`, `cache_write_tokens` = every cache write, `body_key` = `''|'ch'`, `cache` = the response-cache enum. Added: `key_id`, `key_kind`, `alias_id` (zero UUID = none), `origin` (default `app`), `purpose`, `api_type`, `model_kind` (default `chat`), `ingress_format`, `egress_format`, `translated`, `attempts`, `abort_action`, `finish_reason`, `ket_overhead_us`, `tokens_cache_write_5m`, `tokens_cache_write_1h`, `usage_estimated`, `upstream_cost_micros`, `client`, `trace_id`, `log_level`, `log_level_source`; the rest of the §17.2 columns arrive with their features. `ai_bodies` has `request_ref`/`response_ref` and a non-null `user_id` (zero = none). `ai_spend_daily` (UTC days) and **`ai_spend_15m`** (in place of an hourly rollup, §10.1) are fed by materialized views; `saved_micros` is left out until the response cache (#83). `ai_requests_inflight` (§20) is not built yet.

The `{aggregating_engine}` and `{replacing_engine}` template variables extend 01 §6.4's `{engine}` (§22). Sort keys never hold Nullable columns: absent `user_id`/`alias_id` are the zero-UUID sentinel (OD-65, project-wide convention). Non-key columns such as `ai_requests.user_id` stay Nullable.

Risks
- `ai_requests` is wide (~70 columns). Rows are ~300 B compressed, so 1M requests/day is ~9 GB/month on disk, and the 4 vCPU reference's sustained 2.5k req/s (AI1) would be ~65 GB/day. Retention defaults matter.

---

## 18. Ops, MCP, agent, dashboard, docs

### 18.1 Ops (each `use Ket.Op`; MCP/agent tool = name with `_`)

Parity (R-3, ADR-31): every row is also a secret-key REST endpoint generated from the same registry. Each script-side capability maps to one: smartDecide → `ai.decide.run`, conversation effects → `ai.conversations.set_override/clear_override`, `ctx.spending`/`ctx.user.spending` → `ai.spend.current`, `ai.complete` from scripts → the proxy endpoints themselves (§2.1), prompt rendering → `ai.prompts.render`. Dashboard-only-looking features (playground, simulate, estimator quality) are Ops too.

| Op | Permission | Confirm |
|---|---|---|
| `ai.providers.list/get/create/update/delete/test` (create/update take `scope` = `{org}` or `{project}` (owner), `baseUrl`, `apiKey` (sensitive, write-only), `apiType`, `scriptId` for `custom` (project scope only), `headers`; `list` with a project scope returns the effective set with each row's `owner` and whether it is overridden or disabled; `update` of an org provider under a project scope takes only `disabled` (and optional `env_id`) and writes `ai_provider_disables`) | `ai:read` / `ai:admin` (org scope: granted at org scope, §11) | delete: `:destructive` |
| `ai.providers.simulate_convert` (§4.4 dry run of a `custom` script on sample bodies) | `ai:write` | — |
| `ai.jobs.list/get/cancel` (video jobs, §24.4; the REST endpoints of §2.1 are the client surface) | `ai:read` / `ai:write` | — |
| `ai.catalog.list/get/override/sync` | `ai:read` / `ai:admin` | — |
| `ai.direct_models.list/set` (per-model direct access toggle + `on_client_abort`, OD-57) | `ai:read` / `ai:admin` | `:production` |
| `ai.settings.get/update` (env AI settings: log level default, `auto_pin_ttl_min`, drain cap, judge sampling, `ai_store_media`, `ai_media_retention_days`, `ai_video_job_ttl_min`, `ai_decide_min_confidence`) | `ai:read` / `ai:admin` | `:production` |
| `ai.aliases.list/get/create/update/delete` | `ai:read` / `ai:write` | delete: `:destructive` |
| `ai.aliases.set_targets` (env) | `ai:write` | `:production` |
| `ai.routing_rules.list/create/update/delete/reorder` | `ai:write` | `:production` |
| `ai.budgets.*`, `ai.rate_limits.*` | `ai:write` | `:production` |
| As built (#82): `ai_budgets.list/get/status/create/update/delete`, `ai_rate_limits.list/get/create/update/delete` (reads `ai:read`; delete `:destructive`), `ai_virtual_keys.list/get/create/update/revoke` (`keys:read` / `keys:write`) | | |
| `ai.virtual_keys.create/update/revoke` (wraps `keys.*` with kind `vk`) | `keys:write` | revoke: `:destructive` |
| `ai.requests.list/get` | `ai:read` | — |
| `ai.requests.get_body` | `ai:read`; masked without `pii:read` (OD-26) | — |
| `ai.conversations.list/get/set_override/clear_override` | `ai:read` / `ai:write` | — |
| `ai.spend.query` (group by key/user/alias/model, period) | `ai:read` | — |
| As built (#79): `ai_settings.get/update`, `ai_spend.current`, `ai_spend.query`, `ai_requests.list/get/get_body` (the one-dot Op grammar of #138) | | |
| As built (owner item 3i, #360): `ai_conversations.get_storage` / `set_storage` ("Store conversations", `ai:read` / `ai:admin`), `ai_conversations.list` filters and `source`, `ai_spend.cache` (prompt-cache hits and savings per alias / provider / model) | `ai:read` | — |
| As built (#165, §25.4): `ai_endpoints.list` (a model's endpoints in OpenRouter's shape, `buckets: true` adds the 5-minute uptime buckets) and `ai_status.get` (the plan's `ai.status`); `ai_spend.current` takes `app`, `ai_spend.query` groups by `app`, `ai_requests.list` filters by `app` | `ai:read` | — |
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
- Models & aliases: alias editor (with kind) with usage description, per-env targets editor with live health (incl. client-abort behavior), catalog browser with the per-model **direct access** toggle (OD-57).
- AI settings: env log-level default, `ket.auto` pin TTL, drain cap, judge sampling.
- Providers: registry table (slug, baseUrl, apiType, key fingerprint per env), preset picker, test button, live breaker status, and for `custom` the attached script with its `simulate_convert` test panel.
- Routing: rules editor (expression autocomplete from the flags plan), "why" simulator.
- Budgets & limits, Virtual keys.
- Satisfaction: overview and estimator quality.
- Caching: prompt-cache analytics, response-cache stats, purge.
- Prompts, Playground, Guardrails. Later: Evals.

As built (owner request 2026-11-30, #358): the catalog tab adds **Add model** and a row menu **Edit / Reset override** (a form over `ai_catalog.override`: provider, upstream id, kind, input/output price, context window and capabilities up front; name, max output, cache prices, per-request price, release date and any other field as JSON behind "+" chips; an edit pins the row's current values plus the changes, Reset returns it to its source) and **Add models to provider** (pick a models.dev provider and a Ket provider, the preview is the `ai_catalog.import` dry run with the resulting ids, a keep-prefix checkbox and an overwrite choice for conflicts). Every model field (alias targets, routing rules, presets, budgets, guardrails, playground, eval judge, prompts, conversation overrides and the Add model form) is one `ModelCombobox`: catalog suggestions with kind, context and prices, filtered by the selected provider (or aliases plus `<provider>/<model>` names, a typed `<slug>/` narrowing to that provider), free text always kept; the alias target placeholder is a model of the selected provider, never a fixed one. The agent's models are its `ket.agent.*` aliases (edited as alias targets) and scripts name models in code, so neither has a separate field.

### 18.3 Docs deliverables (markdown in the repo, R-4)

All pages are markdown files in the repo's docs tree (08 §4 owns the layout); there is no docs site. `llms.txt` and the docs MCP serve them (07). Only the latest version is kept (OD-78).

- **Quickstarts:** "Swap your base URL" for the OpenAI, Anthropic and Google SDKs, and for raw curl. Each has a copy-paste snippet tested in CI.
- **Providers:** the registry and the four apiTypes (what each adapter assumes), preset recipes (Azure OpenAI, Bedrock Mantle, vLLM, Ollama, Groq, …), the `custom` conversion-hook reference (generated from `@ket/script-types`) with worked templates (Vertex AI, SigV4 Bedrock), and the model-kind support matrix (§24.1).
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

Reference node: **4 vCPU / 8 GB / NVMe** (OD-39, 01 §11), client TLS terminated at the reverse proxy (OD-59). The provider is the `bench/mock-provider` (01 §11.3), extended with OA, AN and GM SSE modes, configurable TTFT, chunk rate, chunk size and error injection. For the built-in apiTypes this table **tightens** 01 P9/P10 and loosens nothing. `custom` providers run scripts on the path and are outside those gates; they have their own rows AI23 to AI25 (§4.4).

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
| AI23 | `custom` provider, non-stream, trivial convert hooks (two sync invokes), 32 KB body. Excluded from AI1/P9 (§4.4) | 1k req/s per workerd process (est.) | 4 ms | 30 ms | — | ctx ≤ 16 KB, UDS keep-alive, bodies passed once each way | `k6/ai_custom_provider` |
| AI24 | `custom` provider, first stream chunk overhead (one invoke, no batching wait). Excluded from AI5/P10 | at AI25 load | 2 ms | 15 ms | — | first batch flushes immediately | `k6/ai_custom_stream` (TTFB delta) |
| AI25 | `custom` provider, concurrent streams per workerd process at 10 chunks/s each, `stream_batch_ms` 25 | **100 to 250** (est.; gated by spike S-AI-3) | — | — | ≤ 8 KB script state + batch buffers per stream | event batching, `KET_WORKERD_PROCS` | `bench/ai_custom_stream` |
| AI26 | Non-chat kinds, non-stream passthrough (embeddings, rerank, decisions, images small, STT small): same as AI1 (§24) | 2.5k req/s | 0.8 ms | 3 ms | ≤ 2× body per in-flight req | same path as AI1 | `k6/ai_proxy_mock` (kind matrix) |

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

Spike **S-AI-3** (custom provider streaming, gates AI25): on the reference node with the shipped Vertex template and a mock upstream emitting 10 chunks/s per stream, measure scripts-pool invocations per second at batch windows of 10, 25 and 100 ms, TTFT overhead (AI24) and p99 convert latency under 50, 100 and 250 concurrent streams per workerd process.
- Pass: AI25 holds with p99 `convertStream` ≤ 50 ms and no watchdog kills.
- Fallback: publish the measured concurrency per workerd process, raise the default `KET_WORKERD_PROCS` guidance, and document the built-in apiTypes as the high-concurrency path.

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
- **Provider registry and custom providers**: a `custom` provider with a recorded fixture script is exercised for every `operation` (§4.4) against the mock provider, in both directions (request fixture → expected upstream request; upstream response/SSE fixture → expected client response/SSE with usage). Deploy validation tests cover a missing `convertResponse`, a `.background` registration, and a script attached to a non-custom provider. A conformance test per built-in apiType runs the kind matrix of §24.1 (supported cells pass the golden fixtures; unsupported cells return `unsupported_feature`).
- **Model kinds**: golden fixtures for embeddings, rerank, images, TTS, STT and decisions in `fixtures/ai/<kind>/`, video job lifecycle tests (submit, poll to each terminal state, cancel, expiry, callback delivery with signature) against `bench/mock-provider` extended with an async job mode, and binary redaction tests (no base64 or audio bytes reach `ai_bodies`).
- **Contract tests** against `bench/mock-provider` covering error classification, retries, breaker transitions and sticky determinism (same key → same target across 3 nodes in a `LocalCluster` test).
- **SDK conformance**: official OpenAI (Node, Python), Anthropic (Node, Python) and Google GenAI (Node) SDKs pointed at Ket (mock upstream) in the `e2e` job. Each covers streaming and non-streaming, tools, and error parsing.
- **Live smoke (hand-run, non-gating)**: CI spends nothing on live models, following OD-72. A developer runs `just ai-smoke` with their own provider keys before each release: one cheap model per apiType (and per model kind where a cheap one exists), covering prompt caching (two identical requests → `cached_tokens > 0` on the second), streaming and tools. Its recorded transcripts refresh `bench/fixtures/ai/`.

Open questions — none (live-smoke budget: $0 in CI, OD-72).
Risks — recorded fixtures go stale between releases. The smoke run diffs new transcripts against the fixtures and flags new event types or fields.

---

## 22. Cross-dependencies (interfaces this plan needs from others)

| Subsystem | What this plan needs |
|---|---|
| **01 architecture (registry)** | Add ID prefixes `pmv` (prompt version), `rtr` (routing rule), `bdg` (budget), `grd` (guardrail), `stm` (satisfaction model), `dst` (dataset), `evl` (evaluator), `evr` (eval run). Add error codes from §2.4 (including `provider_script_failed`). Add permissions `ai:read/write/admin/debug`. Add route prefix `/ai/v1beta` (Gemini SDK compatibility). Add CH template vars `{aggregating_engine}`, `{replacing_engine}`. Add PubSub topics `ai_health:<prv_id>`, `ai_spend:<env_id>`, `ai_playground:<run_id>`. Hook ids `ai.onResponse`, `ai.onResponse.background` (v1) and `ai.eval.score` (later) are in 03 §6.2, and the four `ai.provider.*` conversion hooks (§4.4) are added there as a keyed family with no `.background` variant (03 §6.2, §7). Reserved alias namespace `ket.*` and the `ai_requests.origin` column are registered in 01 §15. 01 §2.3: one public hostname split by path (OD-86, §2.1), `ai.conversation.newMessage` sync. |
| **Scripting plan** | Merged into 03 (see §16): `needs: ["messages"]`, `timeoutMs`. Requested (§16): sync `ai.conversation.newMessage` + `.background` variant (R-5) replacing `mode: "sync"`; `ctx.logMode` / `ai.set_log_mode`; `ctx.setAbortBehavior` / `ai.set_abort_behavior`; `Spending` env-only on `ctx.spending` plus `ctx.user.spending` (OD-04). `BaseContext` with `user` (nullable, `props`, `verified`), `config`, `clients()`. Bridge op `ai.smart_decide` → `Ket.AI.Decide.run/2`. Effect types listed in §16 are passed back to `Ket.AI.Hooks.apply_effects/2`. Interned `ModelRef` objects in the host worker. Test workerd pool access for `ai.hooks.simulate`. `events.trigger(name, ctx)` carrying `ctx.data` and the user. |
| **Ingest plan** | `Ket.Ingest.WAL.append/2` and batchers for tables `ai_requests`, `ai_bodies`, `ai_requests_inflight` (RowBinary built by `Ket.AI.Observe`). Event names `$ai_request` (if a lightweight copy into `events` is wanted for funnels: yes, a projection with key props) and `$ai_interaction` with props in §13.2. |
| **Users / Shard** | `Ket.Shard` must accept generic keys (`{env_id, {:cnv, cnv_id}}`) besides `(env_id, user_id)`. Profile cache read `Ket.Users.cached_profile(env, app_user_id, deadline_ms)`. Async `app_user_id → usr_` resolution. |
| **Flags plan** | KEX compiler reusable for routing rules and `on_client_abort.when` (`Ket.Flags.Expr.compile/2` with a custom variable schema) and `flag(key)` evaluation inside rules. Experiments can use satisfaction score and `cost_micros` as metrics. |
| **Feedback plan** | `Ket.Feedback.upsert_estimated(env_id, %{message_id, conversation_id, user_id, predicted_value, predicted_rating, score, confidence, model_version})` and explicit-feedback link by `message_id`. `@ket/react` feedback widget accepts a `prediction` prop fetched by the app backend with `sk` (estimates are never served to `pk`, OD-60). |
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
Also applied: OD-12, OD-26, OD-29, OD-39, OD-45, OD-56, OD-57, OD-61, OD-62, OD-63, OD-64, OD-65, OD-66, OD-72, OD-78, OD-86, R-3, R-4, R-8, R-9.

Open questions for the owner (raised 2026-11-21 with R-8, R-9; defaults apply until answered)
1. Answered (owner, 2026-11-21): "Org-level + project". Providers can be org-level or project-level; a project overrides or disables an org provider (§4.1, §11, R-8).
2. Which kind-specific cells are must-have for the first release: the plan ships every cell in §24.1 marked native or translate; Google image/TTS/STT and OpenRouter image routes are the least certain **[verify]**.
3. Open questions of §24 (video polling and Google video via a `custom` script: answered, see §24).

Risks
- **Translation correctness** is the largest engineering risk. Mitigation: passthrough first (most traffic is same-format), golden tests per cell, strict mode by default.
- **Provider drift and vendor churn**: first-party video APIs were retired within two months of research (OpenAI Videos 2026-09-24, Gemini Veo 3.1 previews 2026-10-22; research/ai-modalities.md), and OpenRouter's Decisions API is alpha. Mitigation: the closed apiType set plus `custom` scripts means a vendor change is a config or script change, not a release; kind translations are small and fixture-tested; every `[verify]` in §24 is re-checked by the live smoke.
- **Provider drift** (new params, signature rules like Gemini 3 thought signatures, Anthropic API versions rejecting sampling params). Mitigation: catalog capability flags, the pre-release live smoke, passthrough tolerance.
- **Memory per stream on BEAM TLS** (S-AI-1).
- **Cost accuracy** depends on catalog prices. Mitigation: OpenRouter-reported cost as cross-check, price effective dates, and a missing-price flag.
- **Legal**: logging prompts is sensitive. The privacy-first default plus redaction and DSR mitigate it, and docs must be precise about what is stored.

---

## 24. Model kinds beyond chat (R-9)

Research and sources: `docs/plan/research/ai-modalities.md` (2026-11-21). Everything marked **[verify]** is re-checked against the vendor docs by the live smoke before release (§21). Vendor APIs for these kinds change faster than the chat APIs (two first-party video APIs were retired within two months of this research), so each kind has a deliberately small Ket surface, a client shape copied from the de-facto standard (OpenAI where it exists, OpenRouter otherwise), and `custom` scripts as the escape hatch.

### 24.1 Kinds, endpoints, apiType support, units

`kind` is a property of the catalog row (§6.1) and of the alias (§6.2). A request to `/ai/v1/<endpoint>` resolves `model` the usual way (alias, or `<slug>/<model>` with direct access) and the resolved alias or catalog row must have the endpoint's kind, else `400 invalid_input:wrong_kind`. Target selection filters by `Adapter.formats/3` (§4.2): a (provider, kind) pair an adapter cannot serve never becomes a target.

| Kind | Client endpoint (§2.1) | `openrouter` | `openai` | `anthropic` | `google` | Usage / cost units |
|---|---|---|---|---|---|---|
| `chat` | §2.1 | native | native | native | native | tokens (§5.5) |
| `embedding` | `POST /ai/v1/embeddings` | native | native (any `/embeddings` server; Voyage-style `input_type` passes through) | none (Anthropic has no embedding model; docs point to Voyage) | translate to `:embedContent` / `:batchEmbedContents` | input tokens |
| `rerank` | `POST /ai/v1/rerank` | native (`/rerank`) | only if the server exposes `/rerank` (Cohere/Jina/Voyage/vLLM-shaped; catalog flag `supports_rerank`) | none | none in the Gemini API **[verify]** | search units |
| `image` | `POST /ai/v1/images/generations` | translate to OpenRouter's image route **[verify path; else Responses `openrouter:image_generation` or chat `modalities`]** | native | none | translate to `generateContent` image output / Imagen `:predict` **[verify]** | images (by size/quality), or tokens when the model bills tokens |
| `video` | `POST /ai/v1/videos` (+ job routes) | native (`/videos`, async) | native for servers exposing the OpenAI Videos job API (first-party OpenAI retired its API 2026-09-24) | none | **`custom` only in v1** (Veo 3.1 previews retired 2026-10-22; successor uses the Interactions API **[verify]**) | seconds of generated video (by resolution) |
| `tts` | `POST /ai/v1/audio/speech` | native | native | none | translate to the Interactions API; output `wav`/`l16` only, no transcoding | input characters, or tokens, or output seconds (per model `billing`) |
| `stt` | `POST /ai/v1/audio/transcriptions` | native (JSON `input_audio` base64; multipart is converted) | native (multipart; a JSON `input_audio` request is converted) | none | translate to `generateContent` with an audio part; text only, no timestamps | seconds of input audio, or tokens |
| `decision` | `POST /ai/v1/decisions` | native (`/api/alpha/decisions`; Jev) | none | none | none | input tokens (output free) |

"none" means the built-in adapter refuses the kind at target-set time. Any cell can still be served by a `custom` provider whose script converts that `operation` (§4.4). `ket.auto` and smart routing are chat-only (a decision-kind model is used only as a decider, §7.5).

**Non-token units.** `%Usage{}` carries `images_out`, `audio_seconds_in`, `audio_seconds_out`, `video_seconds`, `input_chars` and `search_units` next to the token fields (§5.5). Cost = tokens × token prices + units × the catalog's unit prices, in micro-USD: `price_image` (or `unit_prices.image["<size>:<quality>"]`), `price_video_second` (or `unit_prices.video_second["<resolution>"]`), `price_audio_second_in/out`, `price_char_in`, `price_search_unit`. An upstream-reported cost (OpenRouter `usage.cost`, or a `custom` script's `costMicros`) always wins and is stored as `upstream_cost_micros`. Units a provider does not report are measured or estimated by Ket and the row gets `usage_estimated = 1`: embedding tokens as bytes/4, rerank as `ceil(documents/100)` per request **[verify per vendor]**, audio seconds from the container header (WAV, MP3, OGG/Opus, M4A, WebM; no decoding, no ffmpeg), TTS characters from the request. The columns are in `ai_requests` (§17.2).

**What stays identical for every kind**, because the pipeline is shared: key auth and `vk` allowlists (alias kinds are visible in `GET /ai/v1/models` as `ket_kind`), routing rules and the `initialPickModel` / `beforeSend` / `onResponse` hooks (`ctx.request.kind` and `ctx.request.api` tell them apart; `lastUserMessage` carries the prompt, input text or query so `smartDecide` and guardrails work; `messages` is empty), target weights, retries, fallbacks and breakers (§7.6 to §7.8), budgets and rate limits (rpm and cost always apply; `tpm` only counts tokens; `ai_spend_daily` gets a `model_kind` dimension), logging levels and `ket-log`, request headers (§2.2), response headers (§2.3). What does not apply: prompt-cache markers, sticky routing, conversations and satisfaction (no conversation is created unless the caller supplies a conversation id for a kind that allows it: none in v1), and the semantic cache. The exact-match response cache (§8.7) is allowed for `embedding`, `rerank` and `decision`, and ignored with a `ket-warning` for the others (generation is not meant to be deterministic, and outputs are large).

### 24.2 Embeddings and rerank

- **Embeddings.** OpenAI shape: `{model, input: string | string[] | number[] | number[][], dimensions?, encoding_format?}` → `{object:"list", data:[{index, embedding}], model, usage:{prompt_tokens,total_tokens}}`. Passthrough to `openai` and `openrouter`. For `google` the adapter maps `input[]` to `batchEmbedContents` (`output_dimensionality` from `dimensions`), returns `data[i].embedding = values`, and estimates usage. Token-array inputs and `encoding_format: "base64"` against Google → `400 unsupported_feature`. Vectors are not stored in logs (§24.8).
- **Rerank.** Shape `{model, query, documents: (string | {text?, image?})[], top_n?, return_documents?}` → `{id?, model, results:[{index, relevance_score, document?}], usage:{search_units}}` (OpenRouter/Cohere/Jina convention). `openrouter` and `openai`-type servers that expose `/rerank` get passthrough with only `model` patched. Documents over the catalog `max_documents` → `400`. A `custom` provider is the way to put Voyage's reranker or Vertex ranking behind this endpoint.

As built (Milestone D, #140):
- Routes `POST /ai/v1/embeddings` (`Ket.AI.Formats` format `:oa_embed`) and `POST /ai/v1/rerank` (`:rerank`); errors in the OpenAI envelope. Validation at ingress: embeddings `input` is a string, ≤ 2048 strings, a token array or ≤ 2048 token arrays, `dimensions` a positive integer, `encoding_format` `float|base64`, `input_type` a string; rerank `query` a non-empty string, 1 to 10 000 `documents` (strings or `{text?, image?}`), `top_n` a positive integer, `return_documents` a boolean. Neither kind streams.
- Kind check: the alias's kind, or for a direct name the catalog row's, must be the endpoint's (`invalid_input`, `details.reason = "wrong_kind"`); **decided:** a direct name the catalog does not list is unchecked (its kind is unknown, as the alias target check already only warns). Kind-aware target filtering: the first resolved target whose adapter serves the kind is used (`Ket.AI.Adapter.formats/4`: the adapter's `formats/3`, plus `rerank` on an `openai` server whose catalog row has the `supports_rerank` capability, next to `settings.supports_rerank`); none → `unsupported_feature`. The same function backs the target-set check (`ai_aliases.set_targets`). **[added]** provider settings `supports_rerank` and `supports_video` (openai) are now accepted by the registry (§4.1); the adapter already read them.
- Google embeddings: `input[]` → `batchEmbedContents` with `outputDimensionality` from `dimensions` and **[added]** `taskType` from a Voyage-style `input_type` (`query` → `RETRIEVAL_QUERY`, `document` → `RETRIEVAL_DOCUMENT`); `values` → `data[i].embedding`; `model` is the upstream model; usage from `usageMetadata.promptTokenCount` when present, else input bytes / 4 rounded up (`usage_estimated`). Upstream errors of a translated request come back in the OpenAI envelope with the upstream status and message. Rerank honours the catalog's `max_documents` (`invalid_input`); search units come from `usage.search_units`, Cohere's `meta.billed_units.search_units` or, billed in tokens (Jina-style `usage.total_tokens`), as input tokens; with neither, `ceil(documents / 100)` search units, flagged. No conversation id is forwarded for these kinds.
- Units: `Ket.AI.Usage` carries `images_out`, `audio_seconds_in/out`, `video_seconds`, `input_chars`, `search_units` on every normalized usage; `Ket.AI.Catalog.cost/3` prices them (with an optional `variant` for `unit_prices.image["<size>:<quality>"]` / `unit_prices.video_second["<resolution>"]`, a used unit without a price sets the missing-price flag). The request telemetry carries `model_kind`, `egress_format` and `translated`; ClickHouse migration `0140_ai_units.sql` adds `model_kind`, `units_*`, `media_bytes_out` and `usage_estimated` to `ai_requests` (the writer, #79, maps them). The shipped catalog adds `gemini-embedding-001` (google), `openai/text-embedding-3-small` and `cohere/rerank-v3.5` (openrouter) **[verify]**.
- Golden fixtures: `bench/fixtures/ai/kinds/*.json` (client request, expected upstream request, upstream answer the mock serves with `x-mock-fixture`, expected client answer and usage), asserted in `server/test/ket_web/ai_kinds_test.exs`. Not built here: the `$vector` placeholder in `ai_bodies` is #79's `Ket.AI.Observe`; the exact-match cache for these kinds is #77; `ctx.request.kind` in hooks arrives with the hook runner.

### 24.3 Image generation

`POST /ai/v1/images/generations`: `{model, prompt, n?, size?, quality?, response_format?: "b64_json" | "url", background?, output_format?}` → `{created, data:[{b64_json? | url?, revised_prompt?}], usage?}`. Passthrough to `openai`. For `google`, the adapter builds a `generateContent` request asking for an image part (aspect ratio mapped from `size`), and converts `inlineData` to `b64_json`; `n > 1` becomes `n` sequential calls (capped at 4; usage is summed). `response_format: "url"` against a provider that returns base64 only works when media storage is on (§24.8; Ket serves `GET /ai/v1/outputs/{air_id}/{index}`), else `400 unsupported_feature`. Results are not cached. Image edits and variations are **later**. Large JSON bodies (a 4 MB base64 image) are the AI2 profile (1 MB budget class), not AI1.

As built (Milestone D, #141):
- Route `POST /ai/v1/images/generations` (`Ket.AI.Formats` format `:oa_image`, kind `image`), errors in the OpenAI envelope. Validation at ingress: `prompt` a non-empty string, `n` 1 to 10, `size`/`quality`/`background`/`output_format`/`style`/`user` strings, `response_format` `b64_json|url`, `output_compression` 0 to 100; **decided:** `stream: true` → `unsupported_feature` (partial-image streams are not served in v1).
- Passthrough to `openai` and `openrouter` (`/images/generations`, `model` patched). **[added]** OpenRouter provider setting `image_route: "chat"` (`images` default) translates to chat completions with `modalities: ["image","text"]` and `image_config.aspect_ratio` (the plan's fallback if the image route path does not verify); `message.images` data URLs come back as `b64_json`. Google: `generateContent` with `generationConfig.responseModalities: ["TEXT","IMAGE"]` and `imageConfig.aspectRatio` (the supported ratio nearest to `size`; `auto`/missing → none) **[verify]**; `inlineData` → `b64_json`, **decided:** the call's text parts become `revised_prompt`. A translated request makes one call per image (sequential; **decided (review D):** `n` over 4 → `400 invalid_input` before any call); **decided:** a failed later call ends the series and the images so far are returned with `ket-warning: images: <got> of <n> generated` (the calls made are billed), and an answer with no image at all (a safety block) is `502 upstream_error` whose request event still carries the reported (else estimated) usage, since the provider bills it. The Imagen `:predict` route is not built (a `custom` script covers it).
- Usage: `images_out` = images returned; tokens from OpenAI `input_tokens`/`output_tokens`, OpenRouter chat usage and `cost`, or summed `usageMetadata`; with no tokens and no cost the input is the prompt estimate (`usage_estimated`). The request event carries `cost_variant` (`"<size>:<quality>"`, the `unit_prices.image` key for `Ket.AI.Catalog.cost/3`; **decided (review D):** a variant missing a part, e.g. `"hd"` or `"1792x1024"`, takes the cheapest key holding every given part), `outputs` and `media_bytes_out`. **[added]** an image model priced in output tokens (no `price_image`) is not flagged missing-price. Shipped catalog rows: `gpt-image-1` and `dall-e-3` (with `unit_prices.image`), `gemini-2.5-flash-image`, `google/gemini-2.5-flash-image` **[verify]**.
- Media storage (§24.8) is `Ket.AI.Media`: env settings `settings.ai.store_media`, `media_retention_days`, `media_max_bytes`, read into the env snapshot (the `ai.settings.*` Op of #79 must list them; until that merges they are set on the environment row). Stored base64 outputs live at `…/ai-media/<yyyy>/<mm>/<air_id>/<index>.<ext>` (month from the UUIDv7 request id, extension sniffed) with `<air_id>/manifest.json` (`key_id`, `key_kind`, outputs); `GET /ai/v1/outputs/{air_id}/{index}` serves them to any `sk` of the env or the creating `vk` (anything else `404 not_found`). With storage on and `response_format: url` stored outputs are answered as `{url}` links (`KET_PUBLIC_URL`, else the request's scheme, host and non-default port); an output that could not be stored (too large, storage or manifest write failure) stays `b64_json` with `ket-warning: images: <c> not stored, answered as b64_json`; `url` against a translated target without storage → `unsupported_feature` before any upstream call; passthrough targets answer `url` themselves. Retention: the daily `Ket.AI.Jobs.PruneMedia` (03:51 UTC) deletes objects past `media_retention_days`. shortcut: upstream `url` outputs (dall-e) are not fetched into storage.
- No base64 in `ai_bodies`: #79's `Ket.AI.Redact.media/1` already replaces `b64_json` values with `{"$media"}` placeholders; writing the stored `ref` into the placeholder and the DSR deletion of media keys land when #79 and this merge (both read `outputs` from the request event).
- Golden fixtures `bench/fixtures/ai/kinds/{openai,openrouter,google}_images.json`, `openrouter_images_chat.json`, `google_images_blocked.json`; `bench/mock-provider` answers Gemini image output and OpenRouter chat `modalities` with a PNG. Asserted in `server/test/ket_web/ai_images_test.exs`.

### 24.4 Video generation (async jobs)

Video takes minutes, so it is a job, not a request, and it is the only kind with server state beyond the request row.

```
POST   /ai/v1/videos                  {model, prompt, duration?, resolution?, aspect_ratio?, generate_audio?, image?, callback_url?}
  → 202 {id:"air_…", object:"video.job", status:"queued", polling_url:"/ai/v1/videos/air_…"}
GET    /ai/v1/videos/{id}             → {id, status, progress?, outputs:[{index, mime, bytes}], usage?, error?}
GET    /ai/v1/videos/{id}/content?index=0   → the video bytes (streamed; Range supported when the source supports it)
DELETE /ai/v1/videos/{id}             → cancel (if running) and delete stored outputs
```

Status values follow OpenRouter: `queued | in_progress | completed | failed | cancelled | expired`. Sequence:
1. **Submit.** Auth, budgets and routing run as for any request. The cost estimate (`duration × price_video_second[resolution]`) is **reserved** against the budgets (§10.2) and stored as `ai_jobs.est_cost_micros`. The adapter submits to the provider (`openrouter`: `POST /videos`; `openai`-type: `POST /videos`; `custom`: `convertRequest` with `operation = "video.submit"`) and the row in `ai_jobs` (§17.1, id = the `air_` id) is written. The client gets `202` after the provider accepted the job; a provider error before that returns synchronously and falls back to the next target like any attempt (§7.7). After acceptance there is no cross-provider fallback (the job lives at one provider).
2. **Poll.** The Oban job `Ket.AI.Jobs.Video` (queue `ai_async`) polls the provider (`GET` the job; `custom`: `convertRequest` with `operation = "video.poll"`, whose `upstream` response goes through `convertResponse`) with backoff 2 s → 30 s, until a terminal state or `expires_at` (`ai_video_job_ttl_min`, default 120). Any node can resume a job (state is in `ai_jobs`; Oban uniqueness per job id). v1 has no provider-to-Ket webhook receiver: Ket polls.
3. **Terminal.** On `completed`, Ket records the real usage (`video_seconds`; provider-reported, else the requested duration), computes cost, releases the reservation, updates spend counters, **emits the single `ai_requests` row** (ts = submit, `latency_ms` = to terminal) and, if `ai_store_media` is on, copies the outputs to object storage (§24.8). On `failed`, `cancelled` or `expired` the reservation is released and cost is the provider-reported amount or zero. Until then the in-flight start row in `ai_requests_inflight` (§20) covers node crashes.
4. **Result delivery.** Polling `GET` or the client webhook. `callback_url` (sk keys only; a `vk` caller gets `400`) is called by `Ket.Egress` with the SSRF guard (01 §13) on every terminal state: body `{type: "video.generation.<completed|failed|cancelled|expired>", created_at, data: {id, status, usage, error, outputs}}`, headers `ket-signature: t=<ts>,v1=<hex HMAC-SHA256 over "ts,rawbody">` (the same scheme OpenRouter documents for its own video webhooks) and `ket-idempotency-key`, 5 retries with exponential backoff, signed with the project secret `ai_callback_secret` (created on first use). Receivers verify exactly as in OpenRouter's guide.
5. **Content.** `GET …/content` streams from the stored copy if present, else proxies the provider's content URL with Ket's provider key (so provider credentials and expiring URLs never reach the client). If the provider URL has expired and nothing is stored: `410 gone` with `error.code = "output_expired"`.

Ops: `ai.jobs.list/get/cancel` (§18.1). Scripts have no video-specific hooks in v1; the sync AI hooks fire once at submit and `ai.onResponse` fires at the terminal state with the final usage.

As built (Milestone D, #142):
- Routes: `POST /ai/v1/videos` (`Ket.AI.Formats` format `:oa_video`, kind `video`) goes through the proxy like every kind (auth, alias or direct name, kind check, kind-aware target: `openrouter`, or `openai` with `settings.supports_video`; anything else `unsupported_feature`). Validation at ingress: `prompt` a non-empty string, `duration` a number above 0 and at most 600 (default 8 for the estimate), `resolution`/`aspect_ratio`/`size`/`seconds`/`user` strings, `generate_audio` a boolean, `image` a string or object, `callback_url` an http(s) URL ≤ 2048 bytes. `callback_url` never reaches the provider. **[added]** an `openai`-type target gets OpenAI's `seconds` (string) and `size` filled from `duration` and a `WxH` `resolution` when the client sent none. The provider's 2xx must carry its job `id` (else `502 upstream_error`); the client gets `202 {id, object:"video.job", status, model, polling_url, created_at, expires_at}` and no request event yet. A provider error before acceptance is answered at once (and emits its request event); there is no cross-target fallback yet for any kind (§7.7 lands with #76). `KetWeb.AI.Videos` serves `GET /ai/v1/videos/{id}` (`{id, object, status, model, progress?, outputs:[{index, mime, bytes, url, stored}], usage?:{video_seconds, cost, cost_micros}, error?, polling_url, created_at, completed_at?, expires_at}`), **[added]** `GET /ai/v1/videos` (`{object:"list", data, next}`, newest first, `limit`/`after`/`status`), `GET …/content?index=0` and `DELETE …` (cancel if open, delete stored outputs, answers the job with `deleted: true`). A `vk` key reads, lists and deletes only its own jobs, an `sk` key every job of its environment (anything else `404`). Content before `completed` is `409 conflict`.
- State: `ai_jobs` (`Ket.AI.Job`, migration `20261202142000_create_ai_jobs`) with the §17.1 columns plus `org_id`, `project_id`, `key_kind`, `model` (the client's name), `alias_id`, `api_type`, `progress`, `attempts`, `polls` and `completed_at`, which the terminal request event needs. `params` are the request params without `model`, `callback_url` or media (a data-URL or object `image` becomes `{"$media":{"bytes"}}`).
- Poll: `Ket.AI.Jobs.Video` (queue `ai_async: 10`, unique per job id while available/scheduled/retryable) calls `Ket.AI.Videos.poll/1`, which snoozes 2 s, 4 s, 8 s, 16 s, then 30 s (never past `expires_at`). Provider answers parse from OpenRouter (`unsigned_urls`, `usage.cost`), OpenAI (`seconds`, no outputs: content at `<base>/videos/<id>/content?index=<i>`) and compatible servers (`outputs[]`, `usage.video_seconds`); statuses are normalized to the six of §24.4 (`pending` → `queued`, `succeeded` → `completed`, …); golden cases `bench/fixtures/ai/videos/poll_shapes.json`. A provider `404`/`410` on poll fails the job (`not_found`); a provider gone from the environment fails it (`provider_unavailable`); transient errors keep polling. Env setting `settings.ai.video_job_ttl_min` (1..10080, default 120; read into the env snapshot, the `ai.settings.*` Op of #79 must list it): past `expires_at` the job is cancelled at the provider and ends `expired`. **Decided:** resume is a sweep, not provider webhooks: `Ket.AI.Jobs.VideoSweep` (every minute) re-enqueues open jobs whose `next_poll_at` is over a minute late, so a crashed node's or a lost Oban row's job continues on any node.
- Terminal: one conditional update (`status` still open) settles the job, so concurrent pollers cannot double it. `completed`: `video_seconds` as reported, else the requested duration (`usage_estimated`); cost = upstream cost, else `Ket.AI.Catalog.cost/3` with variant = `resolution`; other states cost the reported amount or 0. With `ai_store_media` the outputs are streamed to a temp file (capped by `media_max_bytes`, else `not_stored: too_large`) and stored by `Ket.AI.Media` under `…/ai-media/yyyy/mm/<air_id>/<index>.<ext>` (mime sniffed: mp4, mov, webm) with the manifest, so `/ai/v1/outputs/{air_id}/{index}` serves them too. Then the request event `[:ket, :ai, :request]` is emitted once with the proxy's metadata plus `ts` (submit), `latency_ms`, `job_status`, `cost_micros`, `missing_price`, `cost_variant`, `outputs`, `media_bytes_out` (`status` `:ok`, `:upstream_error`, `:cancelled` or `:expired`); the `ai_requests_inflight` row of §20 is not built (the open `ai_jobs` row plays that part).
- Budget reservation: the estimate is `est_cost_micros` while the job is open; `Ket.AI.Videos.reserved/1` sums an environment's open reservations and `[:ket, :ai, :budget, :reserve | :release]` telemetry marks both ends. shortcut: the budgets of #82 add `reserved/1` to the spent amount when they merge; spend counters (#79) consume the terminal request event.
- Callback: `Ket.AI.Jobs.VideoCallback` (`ai_async`, first try plus 5 retries at 10 s, 1 min, 5 min, 30 min, 2 h; an address the egress guard blocks is not retried) POSTs through `Ket.Egress` (private networks refused). **Decided:** the signature is `ket-signature: t=<unix s>,v1=<hex HMAC-SHA256(secret, "<t>.<raw body>")>` (Stripe/OpenRouter style), the HMAC key is the secret string as stored, and `ket-idempotency-key` is `<air_id>:<status>`; the secret is the project secret `ai_callback_secret` (one value per environment, created on first use, readable with `secrets.reveal`). **[added]** a `vk` key may name a `callback_url` when it is `https` and its host is in the key's `callback_hosts` (exact or `*.example.com`), read from #82's virtual key settings in the snapshot (`limits.vks[key_id].callback_hosts`); until #82 merges every `vk` callback is `400 invalid_input` (`reason: callback_not_allowed`). Test hosts: `config :ket, Ket.AI, callback_allow_hosts:`.
- Content: the stored copy (single `Range` → `206`, unsatisfiable → `416`), else the provider's URL (relative ones against `base_url`) or the default content route, with the client's `Range` forwarded; the provider key is sent only to the provider's own host. Provider `403`/`404`/`410` with nothing stored → `410 output_expired` (`Ket.Error` code `output_expired`).
- Ops `ai_jobs.list` (filters `status`, `key_id`; paged), `ai_jobs.get`, `ai_jobs.cancel` (`delete_outputs`; the provider call runs before the write transaction). Not built: `custom` providers' `video.submit/poll/content` operations (the conversion script runner is #139, not on this branch; such a target is `no_healthy_target` today), the sync AI hooks at submit and `ai.onResponse` at the terminal state (the hook runner, #76/#78), the dashboard view of jobs (track F). The shipped catalog adds `google/veo-3.1` (openrouter, `unit_prices.video_second` by resolution) **[verify]**.
- Tests: `server/test/ket_web/ai_videos_test.exs` against `bench/mock-provider`'s job mode, extended with `video_hang`, `video_gone`, `video_shape=openrouter|openai`, the `status` knob on submit and single-range content (`KetMock.Provider.video_bytes/0`).

### 24.5 Text-to-speech

`POST /ai/v1/audio/speech`: `{model, input, voice, response_format?: "mp3" | "opus" | "aac" | "flac" | "wav" | "pcm", speed?, instructions?, stream_format?}` → raw audio bytes, `Transfer-Encoding: chunked`, `content-type` by format. Passthrough to `openai` and `openrouter`: the relay of §3.3 with **no SSE scanner** (bytes are relayed as they come, same backpressure, same client-abort policy; `drain` is not offered for TTS, abort always cancels). `google` is translated to the Interactions API (`response_format: {type:"audio"}`, `stream: true`); its streaming output is headerless 24 kHz mono PCM (`audio/l16`) and its unary output WAV, so `response_format` other than `wav`/`pcm` against a Google target → `400 unsupported_feature` (Ket does not transcode). Usage: input characters from the request (and tokens or seconds where the catalog's `billing` says so); output seconds estimated from bytes and the format's bitrate, flagged `usage_estimated`. Audio bytes are never stored (§24.8).

As built (Milestone D, #143):
- Route `POST /ai/v1/audio/speech` (`Ket.AI.Formats` `:oa_speech`, kind `tts`). Validation: `input` a non-empty string, `voice` a non-empty string or `{id}` (custom voices), `response_format` `mp3|opus|aac|flac|wav|pcm`, `speed` 0.25 to 4, `instructions` a string, `stream_format` `audio|sse`. Passthrough to `openai` / `openrouter` with `model` patched and `accept: */*`; the answer is relayed chunk by chunk with the upstream `content-type` (no scanner, no `: ping` bytes, a client abort always cancels). With `stream_format: sse` the last 8 KiB are kept to read `speech.audio.done` usage. **Decided:** a mid-stream upstream failure ends the chunked response early (raw audio has no error frame); the row says `upstream_error`.
- Google: `POST /v1beta/interactions` `{model, input, response_format: {type: "audio"}, stream, generation_config.speech_config.voice, system_instruction (from instructions)}` **[verify]**. `wav` (**decided:** also the default when `response_format` is absent) is unary: `outputs[].data` decoded and sent as `audio/wav`, output seconds measured from the WAV header; `pcm` streams: SSE `content.delta` `delta.data` decoded to raw PCM (`audio/l16; rate=24000; channels=1`). Other formats → `unsupported_feature`; `speed` → `unsupported_feature`, or dropped with `ket-warning: speed_dropped` under `ket-translation: lenient`.
- Usage: `input_chars` from the request; `audio_seconds_out` estimated from bytes at the format's nominal rate (`Ket.AI.Audio.estimate_seconds/2`: pcm/wav 48 000 B/s, mp3 16 000, aac 8 000, opus 4 000, flac 24 000), flagged; tokens from the provider (SSE, Interactions `total_input_tokens`/`total_output_tokens`), else the input estimate (bytes / 4) when the catalog row's **[added]** `billing` field is `tokens` (`billing`: `tokens | chars | seconds`). Shipped rows **[verify]**: `tts-1`, `gpt-4o-mini-tts`, `gemini-2.5-flash-preview-tts`.

### 24.6 Speech-to-text

`POST /ai/v1/audio/transcriptions`: OpenAI multipart `{file, model, language?, prompt?, response_format?: json | text | verbose_json | srt | vtt, temperature?, timestamp_granularities?}` (a JSON body with `input_audio:{data (base64), format}` is also accepted, as OpenRouter's is) → `{text}` (or the chosen format). `openai` passes multipart through; `openrouter` receives the JSON form (Ket base64-encodes the file, or forwards multipart when the model supports it); `google` gets a `generateContent` call with an audio part and a "transcribe" instruction and returns `{text}` only, so `verbose_json`, `srt`, `vtt` and timestamps → `400 unsupported_feature` (lenient: dropped with `ket-warning`). The upload is buffered up to `ai_max_body_bytes` (32 MB, above provider limits of about 25 MB, which the provider enforces) and spooled to disk past 1 MB. Usage: audio seconds from the provider, else from the container header (§24.1). The transcript text is stored redacted at `full` log level like any response; the audio is not (§24.8). `audio/translations` is **later**.

As built (Milestone D, #143):
- Route `POST /ai/v1/audio/transcriptions` (`:oa_transcribe`, kind `stt`). Multipart is parsed with `Plug.Parsers` (limit `max_body_bytes`; the file part is spooled to a temp file, read back and removed); JSON takes `input_audio: {data (base64), format}`. Both become one body with the file's bytes, filename, content type and format (magic bytes first, then the declared format or extension). Validation: a non-empty file, `response_format` `json|text|verbose_json|srt|vtt`, `temperature` 0 to 1 (multipart strings are parsed), `timestamp_granularities` of `word|segment`, `language`/`prompt` strings; **decided:** `stream: true` (OpenAI's streamed transcripts) → `unsupported_feature`. Other string fields pass through to OpenAI.
- `openai`: multipart rebuilt with the upstream model (lists as `name[]`), a JSON request converted to multipart. `openrouter`: JSON with the file base64-encoded (**decided:** always JSON; the "multipart when the model supports it" variant waits for a catalog flag). `google`: `generateContent` with a transcribe instruction (plus `language` and `prompt` hints), an `inlineData` audio part and `generationConfig.temperature`; the answer becomes `{text, usage: {type: "tokens", …}}` or plain text for `response_format: text`; `verbose_json`/`srt`/`vtt` and `timestamp_granularities` → `unsupported_feature`, or dropped with `ket-warning: <field>_dropped` under `ket-translation: lenient`.
- Usage: OpenAI `usage` `{type: "duration", seconds}` → `audio_seconds_in`, `{type: "tokens", input_tokens, output_tokens}` → tokens, `cost` → upstream cost; seconds the provider omits come from the container header (`Ket.AI.Audio.duration/1`: WAV, MP3 Xing/VBRI/CBR, Ogg Opus/Vorbis, FLAC, MP4/M4A, WebM), flagged `usage_estimated` only when the provider reported nothing billable. Shipped rows **[verify]**: `whisper-1`, `gpt-4o-mini-transcribe`.
- No audio bytes reach logs or the request event (asserted in `server/test/ket_web/ai_audio_test.exs`); the `ai_bodies` placeholders are #79's `Ket.AI.Observe`. Golden fixtures `bench/fixtures/ai/kinds/{openai_speech,google_speech_wav,google_speech_pcm,openai_transcription,openrouter_transcription,google_transcription}.json`; the mock serves raw (`body_base64`) and SSE (`sse`) fixture answers, Gemini `…/interactions`, speech `stream_format: sse` and text transcripts.

### 24.7 Decision models

A decision model returns a typed answer with probabilities instead of text. The reference implementation is TypeSafe's **Jev** (`typesafe/jev-1.14`, alias `~typesafe/jev-latest`) on OpenRouter's Decisions API (research/ai-modalities.md §1).

`POST /ai/v1/decisions` (pass-through of OpenRouter's shape, which is alpha upstream and may change): `{model, state: [text | {type:"image_url" | "input_audio" | "video_url", …}], questions: {<name>: {type: "choice" | "noul" | "score" | "box", instructions, criteria?}}, assets?}` → `{<name>: {type, …probabilities, confidence}, usage?}`. Question types: `choice` (one of named options, per-option probability), `noul` (probability of yes), `score` (ordered levels), `box` (image bounding box). The adapter for `openrouter` maps a `…/api/v1` base URL to `…/api/alpha/decisions`; no other built-in apiType serves the kind, and a `custom` script can put any classifier behind the same shape (this is also how an in-house model or a moderation classifier is exposed). Pricing is input tokens only (`price_output = 0`); upstream `usage.cost` is authoritative. Supported question and media types vary per model; an unsupported combination is a `400` from the provider, passed through.

Two uses: apps call the endpoint directly for routing, moderation, scoring or labeling, with budgets, logs and hooks like any request; and `utils.smartDecide` / `ket.auto` use a decision-kind model as the decider (§7.5 step 6), which is cheaper and gives calibrated confidence. OpenRouter's own auto-routers (`openrouter/auto`, `typesafe/jev-router`) are different: they are chat models that pick the serving model internally, and are used as ordinary chat targets (§4.2).

As built (Milestone D, #144): `KetWeb.AI.Proxy` with `Ket.AI.Decisions` (not a separate `KetWeb.AI.Decisions`). The body is validated at the edge (`state` a string or 1 to 64 items, 1 to 32 questions of the four types, `criteria` an option → description map); the OpenRouter adapter patches `model` and forwards the rest. The shipped catalog lists `typesafe/jev-1.14` and `~typesafe/jev-latest` (kind `decision`, $0.042 per million input tokens, output 0, `vision`; **[verify]**), and the OpenRouter sync maps the `decisions` output modality to kind `decision`, so an unmapped `ket.decider` on an install with an OpenRouter provider decides with Jev. Added (owner ruling, Milestone D): a `decision` alias may target a chat model with `json_schema` (open question 1 below, answered yes). Such a target gets the questions as structured output in its native chat format (OpenAI/OpenRouter `response_format` json_schema, an Anthropic forced `answer` tool, Gemini `responseSchema`), one `{answer, confidence}` object per question, sorted by name so the system prompt is byte-stable; the answer comes back per question as `{type, answer, confidence, probabilities}` (`choice`: the answer gets `confidence`, the other options share the rest; `noul`: `yes`/`no`), `score` as `score` (0 to 1), `box` as `box` (`x_min, y_min, x_max, y_max`), and `usage` as the chat call's `prompt_tokens`, `completion_tokens` and `cost`. State images reach OpenAI-shaped and Anthropic targets (URLs or `data:` URLs) and Gemini as `data:` URLs; audio only OpenAI-shaped chat; anything else is `unsupported_feature`. A model the catalog does not list is asked natively where its provider has the Decisions API, else as a chat model. A chat model's confidence is self-reported, not calibrated. Golden fixtures: `bench/fixtures/ai/kinds/*_decisions.json`. Not yet: `ai_decide_min_confidence` as an env setting (the per-call `min_confidence` stands in until the env AI settings exist, #80) and the exact-match cache for decisions (§8.7).

### 24.8 Binary payloads, logging and object storage

- **Request path.** Bodies up to `ai_max_body_bytes` (32 MB) are read as today (§3.2 step 1); multipart uploads are parsed streaming, and audio parts past 1 MB spool to a temp file. Generated media returns to the client in the same request except video (§24.4).
- **Logging and redaction.** At any log level, base64 media inside JSON (images in, images out, audio, video), multipart file parts, raw audio responses and embedding vectors are **not** stored in `ai_bodies`. `Ket.AI.Observe` replaces each with a placeholder (`{"$media":{"mime","bytes","sha256"}}`, `{"$vector":{"dims"}}`) before the redactor and compression run (§12.2); text fields (prompts, TTS input, transcripts, rerank query and documents) are redacted and stored as usual. The row keeps the units and sizes (`units_*`, `media_bytes_out`).
- **Media storage (off by default).** Env setting `ai_store_media` (Op `ai.settings.update`, `:production` confirm) stores generated outputs (images, video, TTS audio) in `Ket.Storage` under `org/prj/env/ai-media/yyyy/mm/air_<id>/<index>.<ext>` and writes the `ref` into the placeholder, `ai_jobs.outputs` and the request's output list. Retention `ai_media_retention_days` (default 30) via the storage lifecycle job that already serves `ai-bodies`, capped by `ai_media_max_bytes` per object (default 512 MB; larger outputs are not stored and the row says `media_not_stored: too_large`). Stored outputs are readable at `GET /ai/v1/outputs/{air_id}/{index}` with a key that could have made the original request (an `sk` key, or the `vk` that created it); the dashboard reads them through the same Op (`ai.requests.get_body` extended to return an output ref, masked without `pii:read`). Inputs (uploaded audio, reference images) are never stored.
- **DSR and compliance.** Media keys are listed in the row and deleted by the same DSR path as `ai-bodies` (§12.3). The subprocessor list (06 §5.13) includes every provider in the registry regardless of apiType.

Decided
- Client shapes follow OpenAI where an OpenAI shape exists (embeddings, images, speech, transcriptions), OpenRouter where it does not (rerank, videos, decisions); Ket does not invent a new one.
- Video and decision endpoints are v1 even though their upstreams are young, because the owner asked for them; their isolation (small surface, `custom` fallback, `[verify]` smoke) is the mitigation.
- No transcoding or audio decoding in v1.

Owner confirmed (2026-11-21): polling for video jobs is fine for v1, and Google video through a `custom` script is acceptable (no native Google video cell in v1).

Open questions
1. Should a `decision` alias be allowed to target a chat model with structured output (emulating Jev for providers that have none)? Answered yes by the owner (Milestone D, #144; §24.7 as built).
2. Provider-to-Ket video webhooks (instead of polling): later (polling is confirmed fine for v1), needs a public URL per provider and a verifier per vendor.
3. `vk` callers and `callback_url`: sk-only in v1; opening it needs a per-key host allowlist.

Risks
- Vendor churn in video and decision APIs (see §23). Mitigation above.
- Unit-price catalogs for images, video and audio are less standardized than token prices, and OpenRouter's `/models` sync may not carry them **[verify]**. Mitigation: `ai_catalog_overrides`, upstream-reported cost preferred, missing-price flag on the row.
- Buffering 32 MB uploads and multi-MB base64 results costs memory per request. Mitigation: the AI2 budget class, a per-node cap on concurrent large bodies (`ai_max_concurrent_large_bodies`, default 64), and `413` beyond it.

---

## 25. OpenRouter-parity additions (R-22, 2026-11-22)

Owner: "everything needed for a modern AI proxy (OpenRouter level of availability of features)". This section adds what §1–§24 did not cover and promotes the "later" rows of §1 (Gemini Interactions, batch, image edits/variations, audio translations, Bedrock Converse, semantic cache, moderation/prompt-injection guardrails, evals) to v1. Everything stays an Op (REST, MCP, scripts), tested against `bench/mock-provider` and fixtures only (OD-72); dashboard pages go to track F.

### 25.1 Model variants and request presets (#162)
- **Variant suffixes** on any model slug or alias, parsed before routing (§7.1 step 1) and recorded in the request row (`variant`): `:nitro` (sort targets by throughput), `:floor` (sort by effective price), `:free` (only targets whose catalog price is 0), `:online` (enable the web plugin, §25.2), `:thinking` (reasoning on at the model's default effort), `:extended` (the larger-context target of the same model, §7.7 context fallback). Unknown suffix: `400 invalid_model_variant`. Variants compose (`m:online:nitro`).
- **Presets** (`ai_presets`, project-level, versioned, env labels like prompts §15.1): a named request template (model or alias, `provider{}` preferences, params, system prompt, plugins, transforms, guardrails, log level). Used as `model: "@preset/<name>"`, or `preset: "<name>"` next to a model; request fields override the preset, but a preset's guardrails cannot be removed by the request. Ops `ai.presets.*`.

### 25.2 Plugins (#163)
Request field `plugins: [{id, ...}]` (OpenRouter shape), also settable by presets, routing rules and scripts (`ctx.request.setPlugins`).
- **`web`** (web search). Engine order: provider-native search when the chosen target supports it (OpenAI `web_search` tool, Anthropic `web_search` server tool, Gemini `google_search` grounding, OpenRouter `:online`), else an external **search provider** from a registry like AI providers (`ai_search_providers`: `{slug, kind: exa|tavily|brave|serper|searxng|custom, baseUrl, apiKey secret}`; `custom` = script hook `ai.search(slug).query`). Options `max_results` (default 5), `search_prompt`, `engine`, `web_search_options.search_context_size`. Results are injected as a system message with numbered sources; responses carry normalized `annotations[{type: url_citation, url, title, start_index, end_index}]` in every ingress format. Search cost is billed per request in `usage.cost` (`search_requests`, price from the provider row). Egress follows the script egress policy (03 §5.5).
- **`file-parser`**: PDFs and documents for targets without native file input. Engines: `native` (pass through when the target accepts files), `pdf-text` (built-in text extraction in `ket_native` with an MIT/Apache Rust crate, page and size limits), `ocr` (an alias of kind `ocr` or a vision model, configurable). Parsed text is cached by file sha256 (`ai_file_parse_cache`, 7 days).
- **`response-healing`**: when `response_format` is `json_schema`/`json_object` and the model returns malformed or schema-invalid JSON, Ket repairs it locally (strip fences, close brackets, fix trailing commas, coerce obvious types) and validates against the schema; if still invalid and `healing.retry` (default 1) allows, it re-asks the same target with the validator error. Non-stream only; streams get a final `ket.healing` event with the repaired object. Recorded as `healed: true`.

### 25.3 Message transforms (#164)
Request field `transforms: ["middle-out"]` (OpenRouter shape), also a per-alias default. `middle-out` keeps the system prompt, the first user turn and the most recent turns and drops middle messages until the prompt fits the target's context (token estimate from the catalog tokenizer family, conservative). Default on for targets with context ≤ 8k (OpenRouter behavior), off otherwise. More transforms: `truncate-tool-results` (cap each tool result to N tokens) and `strip-images-if-unsupported`. Every applied transform is recorded (`transforms_applied`) and visible to `ai.onResponse` hooks.

### 25.4 Endpoint stats, status and accounting (#165)
- `GET /ai/v1/models/{slug}/endpoints`: per target uptime (5-min buckets, 30 days, from `Ket.AI.Router.Health`), p50/p95 latency and TTFT, throughput tok/s, error rate, price, context and supported params, in OpenRouter's shape. `GET /ai/v1/generation?id=<request id>`: the request row's stats (tokens incl. cached and reasoning, cost, latency, provider, attempts, cache discount) for the caller's own requests.
- `usage: {include: true}` returns `usage.cost`, `cost_details` and `cache_discount` in the response and the final stream chunk; always on for `sk` callers.
- **Zero-completion insurance**: a request that ends with no output tokens and a provider error or an empty response is not counted against budgets and gets `cost: 0`; the provider cost is still recorded as `provider_cost` for reconciliation.
- **App attribution**: the `HTTP-Referer` and `X-Title` request headers (and `ket-app`) become an `app` dimension on the request row, in spend counters and in insights.
- Status: Op `ai.status` (per provider and target health summary; incidents are breaker-open periods).

### 25.5 Multimodal chat inputs (#170)
The translation matrix (§5.3) gains audio input parts (`input_audio`), video input parts (Gemini native, URL or inline) and file parts by URL, base64 or uploaded file id (§25.6), with per-target capability checks from the catalog (`supports_audio_input`, `supports_video_input`, `supports_file_input`) and either `strict` rejection or the file-parser plugin fallback.

### 25.6 Batch, Files, edits and translations (#166)
`/ai/v1/batches` (OpenAI Batch shape; translated to Anthropic Message Batches and Gemini batch mode; one request row per item at completion; budgets reserved at submit), `/ai/v1/files` (upload, list, get, delete; stored in `Ket.Storage`; referenced by id in chat and batches; retention configurable), `/ai/v1/images/edits` and `/ai/v1/images/variations`, `/ai/v1/audio/translations`, the Bedrock Converse `custom` template (OD-62, promoted) and Gemini Interactions ingress.

### 25.7 Realtime (#169)
`/ai/v1/realtime`: WebSocket passthrough for OpenAI Realtime-compatible targets and Gemini Live (via its adapter), with the same auth, routing (model chosen at connect), budgets (reserved per minute, settled at close), logging levels (no audio bytes in logs) and usage accounting in audio seconds and tokens. One process per session, with idle and max-duration limits.

### 25.8 Semantic cache, moderation and evals (#167, #168)
- Semantic cache (§8.8, promoted): embeddings via an env `embedding` alias, vectors in ClickHouse with cosine search, per-alias threshold (default 0.95), TTL, scoped per env and per user unless shared; never used for requests with tools or temperature > 0.5 unless the alias opts in.
- Moderation and prompt-injection guardrails (§14, promoted): `moderation` via a provider moderation endpoint or a `ket-guard` alias; `prompt_injection_heuristic` (rules plus an optional classifier alias).
- Evals (§15.3, promoted): datasets (from logged requests or uploads), evaluators (exact, regex, JSON schema, LLM-judge alias, script hook `ai.eval.score`), runs against aliases, presets and prompt versions with cost caps, online sampled evals on live traffic, results as Ops and ClickHouse rows.

### 25.2 Plugins (#163): as built (Milestone D)

Added (Milestone D, #163; the §25.2 spec text lives on master):

- **Request field.** `plugins` is read from OpenAI Chat, OpenAI Responses and Anthropic Messages bodies and removed before anything else (Gemini bodies are not decoded, so they take no plugins). Ids `web`, `file-parser`, `response-healing`; `enabled: false` skips one; an unknown id or a bad option is `400 invalid_input` (`details.reason = "invalid_plugin"`). At most 10 entries. Presets (#162), routing rules (#76) and `ctx.request.setPlugins` set the same structure once those land (`Ket.AI.Plugins.parse/1`).
- **`web` engine.** `engine` unset or `native`: the target's own search when it has one, else (unset only) the project's first usable search provider; a slug or kind names a provider. Native per target: OpenRouter (the plugin object is forwarded as is), OpenAI Responses (`tools += {type: web_search, search_context_size}`), OpenAI Chat on a model whose id contains `search` (`web_search_options`), Anthropic (`web_search_20250305` server tool, `max_uses = max_results`), Gemini (`google_search`). No native search and no provider: `400 unsupported_feature` (`details.reason = "plugin_unavailable"`).
- **Search providers** (`ai_search_providers`): project-level, keyed by slug (no id prefix), kinds `exa | tavily | brave | serper | searxng` with default base URLs (SearXNG needs one and may be keyless), `price_micros` per search, `settings.max_results`. The key is the project secret `ai_search_<slug>_key` (one value per environment) or an existing secret. Ops `ai_search_providers.list | get | create | update | delete | test` (`ai:read` / `ai:admin`). shortcut: the `custom` kind (script hook per slug) needs #139's per-slug AI script dispatch. Searches follow the project's script egress policy plus the `Ket.AI` `allow_hosts` setting; a block is `403 forbidden` (`egress_blocked`).
- **Injection and citations.** The query is the last user message (≤ 400 characters); the results join the system prompt as one text (`search_prompt`, then `[n] title / URL / snippet`), so the request is re-encoded from the IR even on passthrough. Each source becomes one citation spanning its first markdown link, else its bare URL, else its `[n]` marker (character offsets, 0–0 when uncited), attached in the client's shape: OpenAI Chat `message.annotations[{type: url_citation, url_citation: {url, title, start_index, end_index}}]`, Responses `output_text.annotations[{type: url_citation, url, title, start_index, end_index}]`, Anthropic `citations[{type: web_search_result_location, url, title, cited_text}]` on the first text block, Gemini `groundingMetadata`. A native search translated to another client format has the provider's own citations (Anthropic text-block citations, Responses annotations, OpenAI Chat annotations, Gemini grounding supports) normalized and re-attached. Streams end, after the format's own end, with an `event: ket.citations` SSE event (`{annotations}` flat objects); shortcut: native citations inside a translated stream are not normalized yet.
- **Search cost.** The request event carries `search_requests`, `search_cost_micros` (the provider row's price), `web_engine` (`native` or `<kind>:<slug>`) and `plugins`; the `ai_requests` writer (#79) stores them and `usage.cost` in the response arrives with #165.
- **`file-parser`.** Engine default: `native` for Anthropic, Gemini, OpenRouter or a catalog row with the `pdf` capability, else `pdf-text`. `pdf-text` is `Ket.Native.pdf_text/3` (lopdf 0.46.0, MIT; dirty CPU; `max_pages` default 100, at most 500; 512 KB of text); `text/*` documents are decoded as text; `ocr` needs `model` (any vision-capable chat model or alias of the environment; there is no `ocr` kind) and adds that call's usage as `plugin_usage`. Only base64 / data-URL documents are parsed; URL and provider-file-id documents pass unchanged. Parsed text replaces the part as `[filename]` + text. Cache `ai_file_parse_cache` keyed by (sha256, `pdf-text:<max_pages>` | `ocr:<model>`), read only when younger than 7 days, pruned daily by `Ket.AI.Jobs.FileParsePrune` (03:53). An unparseable PDF is `400 invalid_input` (`file_unparseable`). The event carries `files_parsed`.
- **`response-healing`.** Active when the IR has a `response_format` (`json_schema` or `json_object`, any client format). Repair: code fence, prose around the value, trailing commas, unclosed strings and brackets, Python `True/False/None`; then coercion to the schema (numeric/boolean strings, scalars to strings); validation by `Ket.Flags.Schema` (the subset Ket checks; `pattern` is dropped since the schema is caller input; a schema outside the subset is only parsed). `retry` (0–3, default 1) re-asks the same target with the failed answer and the validator error appended; the rounds' usage is summed. A repaired answer gets `ket-healed: 1` and `healed: true` in the event; streams end with `event: ket.healing` (`{healed, valid, object}` or `{healed: false, valid: false, error}`).
- **Mock and fixtures.** `bench/mock-provider` serves the five search APIs, a `content` text knob and fixture `upstream_responses` sequences; golden fixtures `bench/fixtures/ai/kinds/plugin_*.json` (Anthropic web search citations, Gemini grounding, a fenced answer, a re-ask pair) and `server/test/fixtures/ai/plugins/hello.pdf`.

### As built (Milestone D, #166): §25.6 batch, files, edits, translations, Bedrock Converse, Interactions

- **Files** (`Ket.AI.Files`, `ai_files`, id prefix `file_`): `POST/GET /ai/v1/files`, `GET /ai/v1/files/{id}`, `…/content`, `DELETE`, in OpenAI's shapes; bytes in `Ket.Storage` under `ai-files/`. Purposes `batch`, `vision`, `user_data`, `assistants`, `fine-tune`, `evals` (clients) and `batch_output` (Ket only). A `batch` file is validated at upload (UTF-8 JSONL, ≤ 50 000 lines, unique `custom_id`, `method: POST`, `url`, object `body`). Cap `config :ket, Ket.AI, max_file_bytes` (default 100 MB). **Decided:** an `sk` key and members see every file of the env, a `vk` key only its own. Retention: `expires_after {anchor: created_at, seconds 3600..2592000}`, else the env setting `settings.ai.files_retention_days` (default: kept), batch outputs 30 days; daily `Ket.AI.Jobs.PruneFiles` (03:53 UTC). Ops `ai_files.list|get|create|delete` (create takes ≤ 8 MB inline text or base64). shortcut: file ids are not yet resolved inside chat bodies (that is #170's file parts, which call `Ket.AI.Files.get/3` + `read/1`).
- **Batches** (`Ket.AI.Batches`, `ai_batches`, id prefix `batch_`): `POST/GET /ai/v1/batches`, `GET …/{id}`, `POST …/{id}/cancel`; Ops `ai_batches.list|get|create|cancel`. Endpoints `/v1/chat/completions`, `/v1/responses`, `/v1/embeddings` and **[added]** `/v1/messages` (Anthropic bodies) and `/v1beta/generateContent` (Gemini bodies); `completion_window: 24h`; **[added]** an optional batch-level `model`. **Decided:** every line names the same model (a batch lives at one provider); line bodies are sent in the endpoint's own format (no cross-format translation). Target choice: the first resolved target with a native batch API (`Ket.AI.Batches.Upstream`: OpenAI Files + Batch behind the new provider setting `supports_batch` (openai, default off); Anthropic Message Batches and Gemini `batchGenerateContent` **[verify]** unless `supports_batch: false`), else **[added] emulated**: Ket runs the items itself through the adapter, 25 per step, 5 at a time, so every built-in apiType batches. The Oban worker `Ket.AI.Jobs.Batch` (new queue `ai_async`, 10) calls `step/1` and snoozes (native polls 5 s growing to 60 s). Past the window the batch is cancelled upstream and ends `expired`. At completion: an output file (2xx, OpenAI result lines with Ket's `air_` request id) and an error file, one `[:ket, :ai, :request]` event per item (`batch_id`, `custom_id`, `batch_mode`), summed `usage` and `cost_micros`. shortcut: `est_cost_micros` (input bytes / 4, `max_tokens` or 1024 output tokens per item, at catalog prices) is stored but not reserved until `Ket.AI.Budgets` (#79) exists; custom providers do not batch.
- **Image edits and variations**: `POST /ai/v1/images/edits` (multipart `image`/`image[]` ≤ 16, `mask`, `prompt`) and `/ai/v1/images/variations` (one `image`) as `:oa_image` with `op: :edit|:variation`: OpenAI/OpenRouter passthrough as multipart; Google `generateContent` with `inlineData` input parts; OpenRouter `image_route: chat` with `image_url` data URLs (variations use a fixed "variation" instruction). Same usage, n-call and media storage rules as §24.3.
- **Audio translations**: `POST /ai/v1/audio/translations` (`:oa_transcribe`, `op: :translate`): OpenAI multipart and OpenRouter JSON to `/audio/translations` **[verify for OpenRouter]**, Google `generateContent` with a translate-to-English instruction.
- **Gemini Interactions ingress**: `POST /ai/v1beta/interactions` (and `/ai/v1/…`), format `:gm_int` (chat), passthrough to `google` providers' `/v1beta/interactions` with the upstream model, streams scanned (`content.delta`, `interaction.complete` usage) **[verify]**; other apiTypes `unsupported_feature` until translation (#74). Stateful fields (`previous_interaction_id`) pass through unchanged.
- **Bedrock Converse**: `templates/ai-providers/bedrock-converse.js`, a `custom` script for OpenAI Chat and Anthropic Messages clients to `POST /model/{id}/converse`, Bedrock API key as Bearer (SigV4 needs the secret inside the isolate, which Ket never allows), non-streamed upstream (Ket synthesizes client streams); tested in `runtime/script-api/test/bedrock_template.test.ts`.
- Mock and fixtures: `bench/mock-provider` gained batch mode (OpenAI files/batches, Anthropic message batches, Gemini batch; `mock_status` fails one item), image edits/variations, translations and text Interactions; golden fixtures `kinds/{openai_image_edit,openai_image_variation,google_image_edit,openai_translation,google_translation,google_interactions}.json`. Tests `server/test/ket_web/ai_edits_test.exs`, `ai_batches_test.exs`.

### 25.5 Multimodal chat inputs (#170): as built (Milestone D)

Added (Milestone D, #170; the §25.5 spec text lives on master):

- **IR.** A `{:video, source}` block next to `{:audio, source}`; audio and video sources are `%{data, mime}`, `%{url}` or `%{file_id}` (audio from OpenAI also carries `format`), and Gemini `videoMetadata` (offsets, fps) rides along as `video_meta`, replayed to Gemini only.
- **Wire shapes.** OpenAI Chat: `input_audio`, OpenRouter's `video_url` (URL or base64 data URL) and `file.file_data` as a data URL, raw base64 or (OpenRouter) a document URL. Gemini: `inlineData` / `fileData` for `audio/*` and `video/*` (Files API URIs are provider file ids). Anthropic: documents only (`base64`, `url`, `file`, `text` sources). Responses: `input_file` (data, `file_url`, `file_id`); no audio or video.
- **URLs.** Audio URLs are fetched through `Ket.Egress` (20 MB) and inlined for OpenAI Chat and Gemini, like images and documents for Gemini and documents for OpenAI Chat; OpenRouter keeps document URLs (`file_data`); video URLs are never fetched (Gemini `fileData`, OpenAI Chat `video_url`).
- **Per-target checks** (`Ket.AI.Translate.accepts?/3`, translated requests): the egress format (audio and video only OpenAI Chat and Gemini), the matrix flags `audio_input`, `video_input` (on for Gemini, OpenRouter and generic OpenAI-compatible servers, off for OpenAI `gpt-*` / `o*`), `file_input`, and the catalog row's `audio`, `video` (new capability; the OpenRouter sync maps the `video` input modality) and `pdf` capabilities, unchecked when the model has no row. OpenRouter takes files for every model. Passthrough requests are left to the provider.
- **Strict vs fallback.** A part the target cannot take is `400 unsupported_feature` in strict mode (documents: the message names `plugins: [{"id": "file-parser"}]`); in lenient mode the proxy adds the `file-parser` plugin (`pdf-text`) when the target has no file input, so base64 documents arrive as text, and what remains is dropped with `ket-warning: dropped=audio_input | video_input | file_input`. Provider file ids of audio and video are refused across formats like those of images and documents; shortcut: Ket's own file ids (`/ai/v1/files`) resolve with #166.
- **Fixtures.** Golden request cases `server/test/fixtures/ai/translate/request/{oa_chat/video, oa_chat/audio_caps, oa_chat/file_no_input, oa_chat/file_no_input_lenient, gm_gen/video, gm_gen/video_lenient, gm_gen/audio_file, an_msg/documents}.json` (a case may give a target `capabilities`); the proxy fallback runs against `bench/mock-provider` (`KetWeb.AIMultimodalTest`).

## 26. Search engines, Ket-managed tools, tool-call hooks and benchmark routing (R-34, R-35)

Specified in `16-ai-search-and-tools.md`, which wins over this file where they disagree: the search engine registry grows to sixteen kinds plus script-registered engines with one result model, an engine chain and per-kind prices (16 §3, replacing the five kinds and the `custom` shortcut of §25.2); provider built-in search moves to a catalog capability `native_search` and is available to scripts (16 §4); `ket_search` and Ket tool handlers run in a tool loop with stitched streaming and per-round accounting (16 §5–§8); routing reads Artificial Analysis, OpenRouter, Ket eval and Ket-measured data, including routing-rule variables and `order_by` (16 §13); pick hooks return fallback chains with `disableFallbacks` (16 §14); the OpenRouter catalog sync gets interval, cron or manual schedules (16 §13.3). Roadmap track J (#300–#324).

## 27. Feature polyfills (R-39)

Specified in `20-ai-feature-polyfills.md`, which wins over this file where they disagree: "Polyfill LLM API feature support" (env default, per-model catalog override, per-request override when the env allows it) turns the lossy features of §5.3 into supported ones by emulation: image `detail` on Gemini, JSON mode and structured output without native support, `n > 1`, provider and Ket file ids, built-in/server tools (native mapping, else run by Ket), audio and video (also on the Responses format), PDF and documents, `parallel_tool_calls` and forced `tool_choice`. Strict mode still refuses what stays lossy. Polyfilled requests cache the provider's raw answer and re-apply the conversion on hits (§8.7, §8.8); injected text stays inside the upstream prompt-cache prefix (§8.2–§8.3); helper calls are `ai_requests` rows with purpose `polyfill`. Roadmap track J (#384–#396).
