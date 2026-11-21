# Research: AI model kinds and vendor endpoint shapes

Researched 2026-11-21 for 04 §24 and the apiType translation matrix. Every fact below was read from the cited page on that date unless marked **[verify]**. Vendor APIs move quickly; the plan keeps these as hand-verified fixtures (04 §21), not as code assumptions.

## 1. "Jev" and decision models

**Jev is a model, found.** Jev is a *decision model* by TypeSafe ("System One" models), early access since 2026-09-15, served on OpenRouter. It does not generate text. It takes `state` (text, and from 1.14 images) plus typed `questions` and returns a typed answer with calibrated probabilities.

| Fact | Value | Source |
|---|---|---|
| Model ids | `typesafe/jev-1.13`, `typesafe/jev-1.14`, alias `~typesafe/jev-latest` | [Jev on OpenRouter](https://openrouter.ai/docs/guides/community/jev.md), [model page](https://openrouter.ai/typesafe/jev-1.13) |
| Endpoint | `POST https://openrouter.ai/api/alpha/decisions` (alpha, "may change"); sibling `POST /api/alpha/extractions` takes `fields` instead of `questions` | [Jev docs](https://openrouter.ai/docs/guides/community/jev.md), [Decisions SDK](https://openrouter.ai/docs/client-sdks/typescript/sdks/decisions/README.md) |
| Request | `{model, state: [text \| {type:"image_url"\|"input_audio"\|"video_url", …}], questions: {<name>: {type, instructions, criteria?}}, assets?}` | same |
| Question types ("primitives") | `choice` (one of named options; per-option probability + confidence), `noul` (yes/no, probability of yes), `score` (ordered levels, probability-weighted position), `box` (image bounding box as fractions) | [What is Jev](https://openrouter.ai/blog/insights/what-is-jev/) |
| Response | keyed by question name; each answer has its probabilities; `usage.cost` in USD | Jev docs |
| Pricing | per input token only, output free; 1.14 listed at $0.042 per million input tokens | [What is Jev](https://openrouter.ai/blog/insights/what-is-jev/) |
| Modalities | text and images in; no audio/video in Jev 1.14. Support varies per provider; unsupported combos return 400 before going upstream | same, Decisions SDK page |
| Streaming | not documented | Jev docs |
| Discovery | `GET /api/v1/models?output_modalities=decisions` **[verify]** (seen only in a search summary) | [search result](https://openrouter.ai/docs/guides/community/jev) |

Related, same vendor: **Jev Router** (`typesafe/jev-router`) is a *router* that uses Jev to pick the model and reasoning effort per request. Chat Completions, Responses and Messages, streaming or not. Plugin `{id:"jev-router", cost_tier: low|medium|high, models, allowed_models, excluded_models}`; the choice is reported under `openrouter_metadata.pipeline` when the request sends `X-OpenRouter-Metadata: enabled` ([Jev Router](https://openrouter.ai/docs/guides/routing/routers/jev-router.md)).

**OpenRouter's "decision" features, closest equivalents:**
- `openrouter/auto`: OpenRouter's general router. A fast decision model rates eleven aspects of the request in one call (task type, difficulty, speed need, vision), then a cost-tier policy (`low|medium|high`) picks model and reasoning effort; later turns avoid switching to keep the prompt cache ([Auto Router](https://openrouter.ai/docs/guides/routing/routers/auto-router.md)). This is the model Ket's `ket.auto` (04 §7) mirrors.
- Decisions API (above): the only first-class "decision model" modality found. It is the user-facing primitive; the routers are products built on it.
- Moderation/classifier models were not found as a separate OpenRouter modality in this pass.

**Consequence for Ket:** "decision model" = a model kind whose API returns typed answers with probabilities, called by apps directly (`/ai/v1/decisions`) and usable by `utils.smartDecide` as a cheaper, deterministic decider than a chat model.

## 2. OpenRouter endpoints per modality

| Modality | Endpoint | Notes | Source |
|---|---|---|---|
| Embeddings | `POST /api/v1/embeddings` `{model, input: string \| string[]}` → `data[{index, embedding}]` | usage/cost fields not documented on the page **[verify]** | [RAG cookbook](https://openrouter.ai/docs/cookbook/evaluate-and-optimize/rag.md) |
| Rerank | `POST /api/v1/rerank` `{model, query, documents: (string \| {text?, image?})[], top_n}` → `results[{index, relevance_score, document{text}}]` | multimodal docs for multimodal rerankers | same |
| Images | SDK `images.generate` "via the image generation router" (path not shown **[verify]**, likely `/api/v1/images/…`). Also the Responses server tool `openrouter:image_generation` on `POST /api/v1/responses` (result = base64 data URL) | | [Images SDK](https://openrouter.ai/docs/client-sdks/typescript/sdks/images/README.md), [preset cookbook](https://openrouter.ai/docs/cookbook/image-generation/preset-enhanced-images.md) |
| Video | `POST /api/v1/videos` (async) → job with `polling_url`; `GET /api/v1/videos/{id}/content?index=0`; `GET /api/v1/videos/models`. Status `pending, in_progress, completed, failed, cancelled, expired`. Webhook via `callback_url` in the body: events `video.generation.{completed,failed,cancelled,expired}`, header `X-OpenRouter-Signature: t=<ts>,v1=<hmac-sha256 hex of "ts,rawbody">`, `X-OpenRouter-Idempotency-Key`. Request fields `model, prompt, duration, resolution, aspect_ratio, generate_audio` | job `usage{cost,is_byok}`; pricing unit not stated | [text-to-video](https://openrouter.ai/docs/cookbook/video-generation/text-to-video.md), [webhooks](https://openrouter.ai/docs/cookbook/video-generation/video-generation-webhooks.md) |
| TTS | `POST /api/v1/audio/speech` `{model, input, voice, response_format, speed?}` → raw audio bytes (mp3/pcm/wav…) | `speed` rejected by some models | [push-to-talk](https://openrouter.ai/docs/cookbook/audio/push-to-talk-button.md), [TTS SDK](https://openrouter.ai/docs/client-sdks/typescript/sdks/tts/README.md) |
| Speech-to-text | `POST /api/v1/audio/transcriptions` JSON `{model, input_audio:{data(base64), format}, language}` or multipart `file` → `{text}` | usage fields not documented **[verify]** | same, [STT SDK](https://openrouter.ai/docs/client-sdks/typescript/sdks/stt/README.md) |
| Decisions | `POST /api/alpha/decisions` | §1 | |

## 3. First-party vendors

| Modality | OpenAI | Anthropic | Google (Gemini API) |
|---|---|---|---|
| Chat | `/v1/chat/completions`, `/v1/responses` | `/v1/messages` | `models/{m}:generateContent` |
| Embeddings | `POST /v1/embeddings` (OpenAI shape is the de-facto standard; every compatible vendor copies it) | **none**; docs point to Voyage AI (`POST https://ai.mongodb.com/v1/embeddings`, usage `{total_tokens}`) ([Anthropic embeddings](https://platform.claude.com/docs/en/build-with-claude/embeddings)) | `models/gemini-embedding-2:embedContent` (+ `batchEmbedContents`), multimodal input, `output_dimensionality`; response `embeddings[].values`; no usage field documented ([Gemini embeddings](https://aistudio.google.com/docs/embeddings)) |
| Rerank | none | none (Voyage `rerank-3` via Voyage API) | none in the Gemini API **[verify]** (Vertex has a ranking API) |
| Images | `POST /v1/images/generations`, `/v1/images/edits` **[verify current models]** | **none** | image-capable Gemini models via `generateContent` (inline image parts) / Imagen `:predict` **[verify]** |
| Video | Sora 2 and the Videos API (`POST /v1/videos`, `GET /v1/videos/{id}`, `/content`) were **shut down 2026-09-24**; no replacement ([OpenAI Videos reference](https://developers.openai.com/api/reference/resources/videos)) | none | Veo 3.1 previews shut down in the Gemini API 2026-10-22; successor `gemini-omni-1.2-flash` (3 to 15 s clips with audio, Interactions API) ([Gemini video](https://aistudio.google.com/docs/video)) |
| TTS | `POST /v1/audio/speech` (raw audio bytes, streamable) | none | Interactions API `POST /v1beta/interactions` with `response_format:{type:"audio"}`, `stream:true`; unary `audio/wav` 24 kHz mono, streaming headerless `audio/l16` ([Gemini speech](https://aistudio.google.com/docs/speech-generation)) |
| Speech-to-text | `POST /v1/audio/transcriptions` (multipart; `text`/`verbose_json`, usage in seconds or tokens by model) **[verify]** | none | audio understanding via `generateContent` with audio parts (not a dedicated transcription endpoint) **[verify]** |
| Decision models | none | none | none |

Takeaways for the translation matrix: Anthropic serves chat only. OpenAI-shaped endpoints (`/embeddings`, `/images/generations`, `/audio/speech`, `/audio/transcriptions`) are the common denominator across OpenRouter, OpenAI and compatible vendors, so Ket's client-facing shapes follow them. Google needs real translation for every non-chat modality. Video has no stable cross-vendor shape (async job, vendor-specific fields), and two first-party video APIs were retired within the last two months, which is why video targets go through OpenRouter or a `custom` script rather than a built-in per-vendor adapter.

## 4. Not found / not verified

- No page named "decision models" as a general OpenRouter category exists beyond the Decisions API and the routers built on it.
- OpenRouter image and rerank/embeddings usage-field shapes, and the exact image-router path, were not on the pages read.
- Anthropic image, audio, rerank: absence inferred from the Anthropic docs recommending third parties for embeddings and rerank; no Anthropic image/audio generation endpoint was found.
