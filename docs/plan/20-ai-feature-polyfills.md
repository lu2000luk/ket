# 20 — AI feature polyfills

Status: v1 plan · 2026-12-03. Owner ruling R-39 (10-decisions Part 2). Roadmap track **J** (09, #384–#396). This file is binding for "Polyfill LLM API feature support": the settings at env, model and request level, the per-feature options, how each option rewrites the request and the response in the four chat formats, the cache and prompt-cache rules, and the accounting of polyfill helper calls. Where it disagrees with 04 §5.3 (the cross-format matrix), §8.7–§8.8 (response caches), §25.2 (`file-parser`) or §25.5 (multimodal inputs), this file wins; 04 §27 points here.

Why a new file: one setting model covers ten features that today end in `Ket.AI.Translate.lossy/4` (a `400 unsupported_feature` in strict mode, a silent drop in lenient mode). Each feature needs its own request rewrite, response rewrite and streaming rule, and some need helper model calls, a media decoder or the tool loop of 16 §5.

## 1. Goals and non-goals

Goals

- **G1 Supported, not dropped.** A client may use built-in/server tools, `n > 1`, provider file ids, audio and video (also on the OpenAI Responses format), PDF and document input, JSON mode, image `detail`, `parallel_tool_calls` and forced `tool_choice` against any chat target. When the target cannot do it natively, Ket emulates it with an option the owner picks.
- **G2 One setting model.** A master flag plus one option per feature, set as an env default, overridden per model in the catalog and, when the env allows it, per request.
- **G3 Native first.** A polyfill never replaces a native capability: when the target has the feature (catalog capability or parameter-matrix flag), the request is translated 1:1 as today.
- **G4 Caches keep working.** The response cache stays correct across polyfill settings. Upstream prompt caching (Anthropic `cache_control`, OpenAI `prompt_cache_key`, Gemini implicit caching) still hits on the injected text.
- **G5 Visible cost.** Every helper call is its own `ai_requests` row (purpose `polyfill`) linked to its parent. The parent lists the polyfills it used.

Non-goals

- No polyfill for features without a defined emulation: file search, computer use, remote MCP connectors, image generation as a tool, shell and apply-patch tools, provider memory. They stay lossy (§4.5).
- No polyfills for `custom` apiType providers (their script converts, 04 §4.4) or for non-chat model kinds (04 §24).
- No Realtime (04 §25.7) and no native provider batches (04 §25.6): batch lines run in the emulated batch mode when a polyfill applies, like Ket tools (16 §1).
- No re-encoding of the media Ket sends on: frames are new images, and transcripts and descriptions are text. Audio and video that the target accepts go through untouched.
- No live provider calls in tests (mocked providers only).

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| Lossy features | `Ket.AI.Translate.adjust/5` steps `file_ids`, `audio`, `video`, `documents`, `server_tools`, `candidates`, `json_object`, `detail`, `parallel`, `forced_tool_choice`; `lossy/4` (400 unless lenient) | each step asks the polyfill planner before it calls `lossy/4` (§3.5) |
| Capability matrix | `Translate.capabilities/0` (`:yes \| :warn \| :no` per egress format), rendered by the "Parameter support" docs page | a fourth state `:poly` (§3.6) |
| Per-target checks | `Translate.accepts?/3`: format, matrix flags `audio_input`, `video_input`, `file_input`, catalog capabilities `audio`, `video`, `pdf` | trigger for the media and document polyfills |
| Catalog | `Ket.AI.Catalog`, capabilities `tools`, `vision`, `pdf`, `audio`, `video`, `json_schema`, `forced_tool_choice`, …; project overrides `ai_catalog_overrides` (Op `ai_catalog.override`) | native-first checks; per-model polyfill settings live in the override (§3.2) |
| Env AI settings | `Ket.AI.Settings` (`settings.ai`), Ops `ai_settings.get/update`, compiled into the env AI snapshot | env polyfill defaults (§3.1) |
| Plugins | `file-parser` (`native \| pdf-text \| ocr`, cache `ai_file_parse_cache` keyed by `(sha256, engine)`), `response-healing` (repair, `Ket.Flags.Schema` validation, re-ask) | the document polyfill reuses the parser; the JSON polyfill reuses repair and validation; the derivation cache extends the parse cache (§6.4) |
| Internal calls | `Ket.AI.Internal` (`origin: :ket_feature`, `purpose`, `properties.parent_request_id`), `record/1` | every helper call (§7.1) |
| Files | `Ket.AI.Files` (`/ai/v1/files`, `ai_files`); Ket's own file ids are not resolved in chat yet (shortcut in `Translate.file_id?/1`) | resolved by the file-id polyfill (§4.4) |
| Audio facts | `Ket.AI.Audio` (container and duration from headers, no decoding) | durations for labels and STT limits |
| STT kind | `/ai/v1/audio/transcriptions` (04 §24.6, #143) | transcripts (§4.6) |
| Search and tool loop | 16 §3–§7: engine chain (#302), built-in search mapping `native_search` (#304), `Ket.AI.ToolLoop` (#305), stitched streams (#306), `ket_search` (#307), tool-call accounting (#310) | server-tool fallback (§4.5) |
| Script sandbox | workerd process pool (#46) | JavaScript code execution (§4.5) |
| Response caches | `Ket.AI.Cache` (exact, key after routing, value = client bytes), `Ket.AI.SemanticCache` | raw entries for polyfilled requests (§6) |

## 3. Settings

### 3.1 Env defaults (`settings.ai.polyfill`)

```json
{
  "enabled": false,
  "allow_request_override": false,
  "send_header": true,
  "count_cost": true,
  "cache_days": 7,
  "features": {
    "image_detail": {"option": "both"},
    "json_mode": {"option": "tool", "stream": "content", "check": "schema", "retries": 3, "repair": true},
    "n": {"option": "parallel", "max_n": 8, "vary_seed": true},
    "file_ids": {"option": "upload"},
    "server_tools": {"option": "native_then_ket", "code_runner": "javascript", "code_alias": null, "code_timeout_ms": 10000},
    "video": {"option": "frames", "frames": 3, "max_px": 768, "fallback": "off", "describe_alias": null, "stt_alias": null},
    "audio": {"option": "off", "describe_alias": null, "stt_alias": null},
    "documents": {"option": "text", "max_pages": 100, "doc_alias": null},
    "parallel_tool_calls": {"option": "both"},
    "tool_choice": {"option": "prompt_retry", "retries": 2}
  }
}
```

- **`enabled`** is the master flag "Polyfill LLM API feature support". It is off by default, so an upgrade changes nothing until the owner turns it on.
- **`allow_request_override`** ("Allow setting polyfill per request") gates §3.3.
- **`send_header`** ("Send polyfilled header") adds the response header `ket-polyfilled` (§7.3).
- **`count_cost`** ("Count polyfill cost and tokens in the HTTP response cost") is described in §7.3.
- **`cache_days`** (1..30) is the retention of the derivation cache (§6.4).
- **`features`** holds one entry per feature of §4. `option` is `off` or one of the feature's option ids. The other keys are that option's sub-settings. A missing feature or key takes the shipped default shown above.

The dashboard and the docs show option ids with their number from §4 ("1 · Prompt instruction"). The API takes the id or the number: `"option": 3` is `both` for `image_detail`.

### 3.2 Per-model override (catalog)

A catalog override (`ai_catalog_overrides`, Op `ai_catalog.override` with `merge: true`) may carry a `polyfill` field:

```json
{"polyfill": {"state": "custom", "features": {"json_mode": {"option": "system_prompt_retry", "retries": 5}, "video": "inherit"}}}
```

- **`state`:**
  - `inherit` (the default, and the value when no override exists): the model uses the env's `enabled` and features.
  - `disabled`: no polyfill for this model.
  - `custom`: polyfills are on for this model, even when the env master flag is off. Each feature is either the model's own entry or `inherit` (the env's entry).
- **Last configured options.** Switching `state` never deletes `features`. A model set back from `disabled` to `custom` gets its last configured options.
- **Scope.** The override is per project, like every catalog override, while env defaults are per environment. So a project's model settings apply in all of its environments, over each environment's defaults.

### 3.3 Per-request override

The override works only when the env has `allow_request_override` on. Otherwise Ket ignores it, adds `ket-warning: polyfill_override_ignored` and does not fail the request.

- **Header:** `ket-polyfill: off`, `ket-polyfill: on`, or `ket-polyfill: on; json_mode=tool; json_mode.stream=buffer; video=frames; video.frames=5`. Options are ids or numbers. A feature set to `inherit` uses the model level.
- **Body field:** `polyfill: {"enabled": true, "features": {...}}`, the same shape as §3.1. It is read from all four chat formats and removed before the body goes upstream (like `plugins`, 04 §25.2).
- **Header wins** over the body field (04 §2.2), key by key.
- **Other sources.** Presets (#162), routing rules (#76) and script calls (`ai.complete({polyfill})`, the request object of the AI request hooks) set the same object. They count as request level and are allowed regardless of `allow_request_override`, because only trusted admins write them (R-1). Only client-sent values are gated.
- **Errors.** A malformed value is `400 invalid_input` (`details.reason = "invalid_polyfill"`), as are an unknown feature or option and a sub-setting out of range.

### 3.4 Resolution

The settings are resolved per **attempt**, after routing and alias resolution. Each target of a fallback chain resolves with its own catalog row, so one attempt may polyfill a feature that the next attempt serves natively.

1. **Master flag.** It comes from the first level that sets it: the request's `enabled`; else the model's `state` (`disabled` gives false, `custom` gives true); else the env's `enabled`.
2. **Features.** When the master flag is on, each feature comes from the request's entry, else the model's entry (unless `inherit` or the model `state` is `inherit`), else the env's entry, else the shipped default. Sub-settings merge key by key along the same order.
3. **Availability.** An option whose prerequisites are missing counts as `off` for this attempt. The response gets `ket-warning: polyfill_unavailable=<feature>:<reason>`. Reasons:
   - `no_alias`: the helper alias is unset, or it does not resolve to a model with the needed capability (`vision`, `audio`, `video`, `pdf`, a `code_execution` tool, or kind `stt`).
   - `no_decoder`: ffmpeg is not installed (§5.1).
   - `no_files_api`: the provider has no Files API, so `upload` falls back to `inline` without a warning; this reason appears only when inlining is not possible either.
   - `no_engine`: no search engine and no native search.
   - `no_sandbox`: the script pool is not running.
   - `no_tool_loop`: #305 is not built.

The resolved value is the `Ket.AI.Polyfill.Resolved` struct: `enabled`, `features` (only the features that are not `off`), `source` (per feature: `env | model | request | default`), `send_header` and `count_cost`. It is put on the translate target as `target.polyfill`. Op `ai_polyfill.resolve` (§8) returns it with the sources for any env, model and sample override.

### 3.5 Pipeline: where polyfills run

```
ingress body ─ Polyfill.parse (header/body override) ─ route ─ per attempt: Polyfill.resolve
  ─ decode → IR ─ Translate.adjust/5  (plans polyfills; pure IR rewrites)
  ─ Polyfill.prepare/3                (IO: files, media, documents; helper calls)
  ─ encode → upstream  [n fan-out · tool loop rounds · JSON/tool_choice retries]
  ─ response: decode → IR ─ Polyfill.respond/3 (or the stream stage) ─ encode for ingress
```

- **`adjust/5` asks first.** Each lossy step calls `Polyfill.plan(st, feature, facts)` before it calls `lossy/4`. When the resolved option applies, the step records `{feature, option}` in the new notes key `polyfills` and returns `{:ok, st}`; then the feature is no longer lossy. When no option applies, `lossy/4` runs as today:
  - in `:strict` and `:strict_params`, what stays lossy is still a `400 unsupported_feature`. The message now names the polyfill feature that would cover it ("… or turn on the `video` polyfill").
  - in `:lenient`, it is dropped with its warning.
- **Pure rewrites happen inside `adjust/5`:** injected prompt text, the `json_output` tool, Gemini media resolution, tool-control text, server-tool mapping and the tools Ket runs. **Rewrites that need IO happen in `Polyfill.prepare/3`**, which the proxy calls after `adjust/5` and before `encode/4`, like `Plugins.prepare/3`:
  - resolving and uploading or inlining file ids;
  - fetching media URLs, extracting frames and audio, transcribing and describing;
  - document extraction and the document helper.
- **Passthrough gate.** A same-format request is not decoded today (it goes to the provider as it is). When the resolved master flag is on, the proxy scans the raw body for the features of §4: `n`, `candidateCount`, `response_format` and its format equivalents, audio, video and file parts, file ids, server tools, `parallel_tool_calls`, `tool_choice` and image `detail`. When the body has one of them and the target lacks it, the proxy decodes the body and runs `adjust(ir, f, f, target, mode)`. This is the path plugins already take (`pre_decoded`). Bodies without such features stay byte-for-byte passthrough.
- **Order.** File ids resolve first, because media and document polyfills need the bytes. Media, then documents, then server tools, `n`, JSON mode, image detail, parallel tool calls and tool choice follow, in the existing step order of `adjust/5`.
- **Response.** The non-streamed response is decoded to the IR, then `Polyfill.respond/3` undoes the request-side changes (§4), then it is encoded for the ingress format. Streams get a polyfill stage in `Ket.AI.Translate.Stream` that maps IR events to IR events between the egress decoder and the ingress encoder.
- **Multi-call polyfills.** `n` fan-out, JSON and `tool_choice` retries, and Ket-run server tools make more than one upstream call. They use the tool loop of 16 §5.3 (`Ket.AI.ToolLoop`), so streaming, limits, abort handling and per-round accounting are shared.

### 3.6 Capability matrix

`Translate.capabilities/0` gains the cell state `:poly`: polyfillable, shown as "polyfill: `<feature>`" on the Parameter support docs page. These rows change:
- "Provider file ids (cross-format)" becomes `:poly` (`file_ids`).
- "Audio input" and "Video input" become `:poly` for `an_msg` and `oa_resp` (`audio`, `video`).
- "JSON mode (`json_object`)" becomes `:poly` for `an_msg` (`json_mode`).
- "Built-in / server tools (cross-format)" becomes `:poly` (`server_tools`; §4.5 lists the tools).
- "`n > 1` (cross-format)" becomes `:poly` (`n`).
- "Image `detail`" becomes `:poly` for `gm_gen` and `an_msg` (`image_detail`).
- "Parallel tool-call control" becomes `:poly` for `gm_gen` (`parallel_tool_calls`).

New rows:
- "Structured output on models without `json_schema`" is `:poly` (`json_mode`).
- "Forced `tool_choice` on models with `forced_tool_choice: false`" is `:poly` (`tool_choice`).
- "PDF / documents on models without file input" is `:poly` (`documents`).

## 4. Features

Format names: `oa_chat` OpenAI Chat, `oa_resp` OpenAI Responses, `an_msg` Anthropic Messages, `gm_gen` Gemini generateContent. "Injected text" is the deterministic text of §6.3. Every injected template carries `polyfill_template_version`, so a change of wording is a cache-key change (§6.1).

### 4.1 `image_detail` — Gemini image detail

- **When.** An image block has `detail` (`low | high | auto`) and the egress format has no `detail` field: `gm_gen`, and also `an_msg` (only option 1 there; options 2 and 3 act as 1). This replaces the `detail_dropped` warning.
- **Options:**
  1. **`prompt`:** a text block is appended right after each image whose detail is `low` or `high`, in the same message: "(Image 2: a quick look is enough; fine detail does not matter.)" or "(Image 2: inspect this image at full detail; small text and fine details matter.)". `auto` gets nothing. The instruction goes after its own image, not after the last message, so the text of an old turn never changes and the prompt-cache prefix stays stable.
  2. **`media_resolution`:** on Gemini models with per-part media resolution (catalog capability `media_resolution_part` **[verify per model]**), the part gets `mediaResolution: {level: MEDIA_RESOLUTION_LOW | MEDIA_RESOLUTION_HIGH}`. Otherwise `generationConfig.mediaResolution` is set to the highest detail asked in the request (one value per request). `auto` leaves it unset.
  3. **`both`:** options 1 and 2 together.
- **Response:** unchanged.

### 4.2 `json_mode` — JSON mode and structured output

- **When.** Any of these:
  - the IR has `response_format: :json_object` and the egress is `an_msg`;
  - the IR has `response_format: :json_object`, the egress is `oa_chat`, `oa_resp` or `gm_gen`, and the catalog row exists without `json_object` or `json_schema`;
  - the IR has `{:json_schema, …}` and the catalog row exists without `json_schema`.
  - A model with no catalog row is unchecked and served natively, as today.
- **New catalog capability:** `json_object` (JSON mode without a schema).
- **Native first.** A `json_object` request to an `an_msg` model with `json_schema` still uses an option below, because Anthropic structured outputs need a closed schema. A `json_schema` request to a model with `json_schema` is always native.
- **The schema text.** It is the canonical JSON of the client's schema: keys sorted, no whitespace. A `json_object` request has no schema; its text is "one JSON object".

**Options:**

1. **`system_prompt`:** a text block is inserted as the first block of the system prompt: "Reply with only a JSON value and nothing else: no prose, no code fences. It must validate against this JSON Schema: `<schema>`". By format:
   - `an_msg`: `system[0]`;
   - `gm_gen`: `systemInstruction.parts[0]`;
   - `oa_chat`: the first part of the leading system message, or a new leading system message;
   - `oa_resp`: the start of `instructions`.
   - **Response:** unchanged, except that a code fence around the whole answer is removed. In a stream, a fence opening the first delta is held back until it is known to be a fence.
2. **`system_prompt_retry`:** option 1, then a check of the whole answer.
   - **The check.** `check: schema` (the default) validates with the `response-healing` validator (`Ket.Flags.Schema` subset). `check: json` only requires valid JSON.
   - **Repair.** With `repair: true`, the healing repair (fences, prose, trailing commas, Python literals, coercion) runs first, and a repaired answer passes.
   - **Retry.** A failing answer is re-asked on the same target. The failed answer is appended as the assistant turn, then a user turn: "That reply was not valid: `<error>`. Reply again with only the JSON." This repeats up to `retries` times (1..25, default 3), as tool-loop rounds.
   - **Final failure.** When the last attempt fails too, the client gets the last answer with `ket-warning: polyfill_json_invalid` and `ket-healed: 0`; the request does not fail.
   - **Streams** are buffered: keep-alive comments every 15 s, then the accepted answer is replayed as normal text deltas.
3. **`tool`:** a function tool is added to the end of the tool list:
   - **The tool:** `{name: "json_output", description: "Return your final answer as this tool's input.", parameters: <schema>, strict: true}`. The name becomes `ket_json_output` when the client already has a `json_output` tool. A schema whose root is not an object is wrapped as `{type: object, properties: {value: <schema>}, required: [value], additionalProperties: false}` and unwrapped in the response. A `json_object` request gets `{type: object}`.
   - **`tool_choice`:**
     - with no client tools, or client `tool_choice: none`: forced to the tool;
     - with client tools and `auto`: `required` (`an_msg` `any`), so the model either calls a client tool or answers through `json_output`;
     - with a client-forced tool: left as it is, so this turn is not a JSON turn.
     - **Models that reject a forced tool choice** (`forced_tool_choice: false`) get `auto` plus option 1's text naming the tool, and one re-ask when the turn ends without a call.
   - **Response:** the `json_output` call becomes text content. The text is the call's raw argument text as the provider sent it, so key order is kept (codecs keep `raw_args` for this call). The call is removed. When it was the only call, the finish reason becomes `stop` (`an_msg` `end_turn`, `gm_gen` `STOP`). When it comes with client tool calls, the text comes first, the client calls stay, and the finish reason stays `tool_calls`.
   - **Streaming (sub-setting `stream`):**
     - `content` (the default): the call's `tool_start` is swallowed, and each `tool_args` chunk is sent on as a text delta, because the argument JSON is the answer text. Other calls are renumbered from 0.
     - `buffer`: the arguments are collected, checked (schema check, no retry), and sent as one text delta when the call ends.
4. **`tool_visible`:** option 3, but the client sees everything.
   - **Response.** The `json_output` call stays in the response as a normal tool call, with its id and arguments. The same JSON follows as the final text content. The finish reason is `stop` when it was the only call. The injected definition is in the upstream body, which the request log shows at `full`.
   - **Streaming.** With `content`, the call streams as tool-call deltas and the text copy follows in one delta when the call ends. Formats with ordered blocks (`an_msg`, `oa_resp`) cannot interleave two open blocks. With `buffer`, both come at the end after the check.
   - **Next turn.** The client sends the call back without a tool result, because it does not know the tool. Ket inserts a hidden result `{"ok": true}` for `an_msg` and `gm_gen`, which require one, and drops the duplicate text, so the upstream history is the one the model produced. Ket recognizes the call by the injected name while `json_mode` applies.

History for option 3: the assistant's JSON text stays text. No round trip is needed.

### 4.3 `n` — several choices

- **When.** `n > 1` (`oa_chat`) or `candidateCount > 1` (`gm_gen`), and any of:
  - the egress format has no equivalent (`an_msg`, `oa_resp`);
  - the request crosses formats;
  - or the matrix flag `candidates` is false: a new flag, default true for `openai` on api.openai.com, OpenRouter and Google, false for other `openai`-type hosts until verified **[verify per provider]**.
- **Native first:** `n` ↔ `candidateCount` between `oa_chat` and `gm_gen` when the target model takes `candidateCount` (catalog capability `candidates`, **[verify per Gemini model]**).
- **Limits.** `n` above `max_n` (1..16, default 8) is `400 invalid_input`.

**Options:**

1. **`parallel`:** `n` upstream calls with the same polyfilled body, started together.
2. **`warm_parallel`:** call 0 runs first; the other `n − 1` start when it shows the prefix is cached. With `warm_until: first_token` (the default), that is call 0's first streamed token: Anthropic and OpenAI make the cache entry available once the response begins **[verify]**. With `complete`, it is when call 0 completes. This turns `n` cache writes into one write and `n − 1` reads.

**Common rules:**
- **Seeds.** With `vary_seed: true` and a client `seed`, call `i` gets `seed + i`.
- **Shared cache settings.** All calls carry the client's `prompt_cache_key`, cache markers and the same sticky provider (04 §8.4).
- **Non-streamed responses.**
  - `oa_chat`: `choices[i]` is call `i`'s choice with `index: i`. The `id` and `system_fingerprint` are call 0's, and the usage is summed.
  - `gm_gen` ingress: `candidates[i]` with `index: i`, and the usage metadata summed.
- **Streams.** Each call's IR events are re-encoded with choice index `i` (`oa_chat` `choices[{index}]`, `gm_gen` `candidates[{index}]`) and interleaved as they arrive under one response id. One summed usage chunk comes at the end, then one `[DONE]`. The stream encoders take the choice index (today they write 0).
- **Failure.** A failing call is retried once on the same target. If it fails again, the whole request fails like a single call would. A streamed request gets the format's error event, and only the calls that ran are charged.
- **Combining.** `n` composes with every other polyfill: each call is the full polyfilled request.
- **Accounting.** The calls are the request itself, not helpers: one row, summed usage, one `attempt_log` entry per call.

### 4.4 `file_ids` — provider and Ket file ids

- **When.** A block's source is `%{file_id}`, and either:
  - the id is foreign to the target: another format, or another provider of the same format (`Translate.file_id?/1` today checks only the format);
  - or it is a Ket file id from `/ai/v1/files` (04 §25.6). This closes the #166/#170 shortcut.
- **Source bytes.** A Ket file is read from `Ket.Storage`. A foreign provider id is downloaded from that provider's Files API. The provider is the one named by `ket-file-provider: <slug>`, else the env's first provider of the id's family:
  - OpenAI `file-…` (`/v1/files/{id}/content`);
  - Anthropic `file_…` (`/v1/files/{id}/content`, only for files the API marks downloadable);
  - Gemini `files/…` (Gemini does not serve uploads back: `400 invalid_input` naming the limit).
  - Downloads use `Ket.Egress` with a cap of 100 MB per file and 200 MB per request.

**Options:**

1. **`upload`:** upload on demand to the target provider's Files API.
   - **The APIs.**
     - OpenAI: `POST /v1/files`, `purpose: user_data`.
     - Anthropic: `POST /v1/files` with the Files API beta header **[verify header]**.
     - Gemini: a resumable upload to `/upload/v1beta/files`, kept 48 h.
     - The block gets the target's id: Gemini `fileData.fileUri`, Anthropic `source: {type: file}`, OpenAI `file_id`.
   - **The mapping** goes in the new app-DB table `ai_file_uploads`, keyed by `(provider_id, key_fp, source_sha256)`. `key_fp` is the first 16 bytes of the SHA-256 of the provider key the attempt uses, because files belong to the key's organization. The table also keeps `upstream_file_id`, `purpose`, `expires_at` (Gemini: upload time + 47 h, so Ket re-uploads early) and `created_at`.
   - **Re-uploads.** An expired mapping is re-uploaded. So is a `404` on the file during the attempt: the mapping is deleted, the file uploaded again, and the attempt retried once.
   - **No Files API.** Providers without one (OpenRouter, generic `openai`-type hosts, Bedrock) use `inline` for that attempt.
   - **Cleanup.** The daily `Ket.AI.Jobs.PruneFiles` also deletes mappings past `expires_at`, and mappings older than 30 days at the provider (`DELETE /v1/files/{id}`).
2. **`inline`:** the bytes go in the block as base64 (`%{data, mime}`), within the URL-inlining budget of `Translate` (20 MB per file, 40 MB per request); over it is `413 payload_too_large`.

Blocks that a media or document polyfill transforms (§4.6–§4.8) use the bytes directly and are never uploaded.

### 4.5 `server_tools` — built-in / server tools

- **When.** `ir.server_tools` holds tools of a format other than the egress format. Today they are lossy.
- **Known tools.** Ket knows three kinds of server tool by their request shape. Every other server tool (file search, computer use, MCP, image generation, shell, memory, maps, `x_search`) stays lossy.

| Kind | `oa_resp` | `an_msg` | `gm_gen` | `oa_chat` | Ket runs it as |
|---|---|---|---|---|---|
| `web_search` | `{type: web_search}` (`search_context_size`, `user_location`, `filters.allowed_domains`) | `web_search_<version>` (`max_uses`, `allowed_domains`, `blocked_domains`, `user_location`) | `googleSearch` | `web_search_options` on search models; OpenRouter `web` plugin | the `web_search` function tool of `ket_search` (16 §5) over the env engine chain (#302) |
| `code_execution` | `{type: code_interpreter, container: {type: auto}}` | `code_execution_<version>` **[verify version and beta header]** | `codeExecution` | — | the `code_execution` function tool (below) |
| `web_fetch` | — | `web_fetch_<version>` **[verify]** | `urlContext` | — | the `web_fetch` tool of 16 §5.2 (needs an engine with a fetch endpoint) |

**Options:**

1. **`native`:** map to the target's equivalent when the target model has it, else the tool stays lossy.
   - **Capabilities checked.** `native_search` (from #304; the search mapping and its search units are #304's), plus the new `code_execution` and `web_fetch`.
   - **Options carried over.** Domain filters, `max_uses` and location are carried where the target has them. Otherwise they are dropped with `ket-warning: polyfill_option_dropped=<kind>.<option>`.
2. **`native_then_ket`:** native when possible, else Ket runs the tool. The request becomes a tool-loop request (16 §5.2). Ket exposes a function tool and runs the model's calls between rounds; the client never sees that function tool.
   - **Web search** runs through `ket_search`'s `web_search` (16 §5), so its engines, hooks, formatter, citations and limits apply.
   - **Code execution, `code_runner: javascript`** (the default). The function tool is `code_execution({code})`, described as "Runs JavaScript (ES2024) in a sandbox without network or files; returns console output, the value of the last expression and any error".
     - **The run.** It runs in a fresh isolate on the script pool (#46) with no bindings. Limits: `code_timeout_ms` (1000..60000, default 10000) of CPU time, the pool's memory limit, and 64 KB of output.
     - **The result** goes back to the model as `{stdout, result, error}`.
   - **Code execution, `code_runner: helper`.** The function tool is `code_execution({code, language: "python"})`.
     - **The run.** Ket sends `code_alias` the code with its native code tool turned on and the instruction "Run exactly this code with your code execution tool and report its output; do not change it". The helper is a model with `code_execution`; the call is non-streamed, purpose `polyfill`.
     - **The result** is the helper's code-execution result (stdout, stderr, exit code), mapped back from its IR blocks.
   - **Web fetch** runs through 16 §5.2.

**Response: server-tool blocks in the IR.** IR responses and stream events gain `{:server_call, kind, id, input}` and `{:server_result, kind, id, result}`:
- `web_search` results are `%{query, results: [%{url, title, snippet, page_age}]}`;
- `code_execution` results are `%{code, language, stdout, stderr, exit_code}`;
- `web_fetch` results are `%{url, title, content}`.

Codecs decode native results into these blocks, and the tool loop produces them for Ket-run calls. Each ingress encoder renders them in its own shape:

| Ingress | `web_search` | `code_execution` |
|---|---|---|
| `an_msg` | `server_tool_use {name: web_search, input: {query}}` + `web_search_tool_result {content: [{type: web_search_result, url, title, page_age, encrypted_content: ""}]}`; text citations | `server_tool_use {name: code_execution, input: {code}}` + `code_execution_tool_result {content: {type: code_execution_result, stdout, stderr, return_code}}` |
| `oa_resp` | `web_search_call {status: completed, action: {type: search, query, sources}}`; `url_citation` annotations | `code_interpreter_call {code, container_id: "ket", outputs: [{type: logs, logs}]}` |
| `gm_gen` | `groundingMetadata {webSearchQueries, groundingChunks, groundingSupports}` | parts `executableCode {language, code}` + `codeExecutionResult {outcome, output}` |
| `oa_chat` | `url_citation` annotations only | nothing (the answer text carries the result) |

- **Streams** use the progress events of 16 §5.4 (`native` progress mode): for example the Anthropic `server_tool_use` block events, Responses `response.web_search_call.*` and `response.code_interpreter_call.*`.
- **Next turn.** Ket-made blocks get ids with the prefix `srvtoolu_ket` (Anthropic) or `ket_` (others). When the client sends them back, the history cleanup of #305 removes or rewrites them, so they never reach a provider that would reject a foreign `encrypted_content`.

### 4.6 `video` — video input

- **When.** A `{:video, src}` block goes to a target that does not accept video (`accepts?(:video, …)` false). That covers every `an_msg` and `oa_resp` target and OpenAI `gpt-*` / `o*` models on `oa_chat`.
- **Responses ingress.** The `oa_resp` decoder gains a Ket extension part `{type: "input_video", video_url | file_id | file_data}`, so Responses clients can send video at all. It decodes to `{:video, src}` and goes to Gemini or OpenRouter natively, else through this polyfill.
- **Getting the bytes.**
  - Base64 sources are used as they are.
  - URLs are fetched through `Ket.Egress`: 100 MB per video, 200 MB per request, 120 s, the same allow-list as images.
  - File ids come through §4.4.
  - Video longer than 3 h is `400 invalid_input` for the frame and transcript options.

**Options** (`N` = `frames`, 1..32, default 3; `max_px` 256..2048, default 768):

1. **`frames`:** `N` frames at the midpoints of `N` equal slices of the duration (`t_i = d · (2i + 1) / 2N`). Each is scaled so that its long side is at most `max_px`, and encoded as JPEG (quality 85).
   - **The blocks.** The video block becomes a label text, then the frames as image blocks: "[Video 1 · clip.mp4 · 42.0 s · 3 frames at 7.0 s, 21.0 s, 35.0 s]".
   - **No vision.** When the target has no `vision` capability, the `fallback` sub-setting applies:
     - `off`: the video stays lossy;
     - `describe`: option 2;
     - `transcript`: option 3.
2. **`describe`:** `describe_alias` (a model that takes video) is asked, non-streamed, with the video and the `describe_prompt`. The default prompt: "Describe this video for someone who cannot see it: scenes, people, actions, on-screen text, and what is said. Be factual and complete." The block becomes "[Video 1 · clip.mp4 · 42.0 s · description]\n<text>".
3. **`transcript`:** the audio track is extracted (§5.1) and transcribed by `stt_alias` (a model of kind `stt`, 04 §24.6). The block becomes "[Video 1 · clip.mp4 · 42.0 s · transcript]\n<text>". A video without an audio track gives "(no audio track)".
4. **`transcript_frames`:** option 3's text followed by option 1's frames.
   - **No vision** uses the same `fallback`: `describe` gives the description plus the transcript, `transcript` gives the transcript only, and `off` leaves the video lossy.

All derived texts and frames are cached and reused (§6.4). The labels are fixed templates, so the same video gives byte-identical blocks on every turn.

### 4.7 `audio` — audio input

- **When.** An `{:audio, src}` block goes to a target that does not accept audio. That covers every `an_msg` and `oa_resp` target and models without `audio`. Responses ingress already decodes `input_audio`.
- **Options:** the video options without frames.
  1. **`describe`:** `describe_alias` (a model that takes audio) with the prompt "Describe this audio: speech (transcribed), speakers, music, sounds and tone."
  2. **`transcript`:** `stt_alias`.
- **The blocks.** The label is "[Audio 1 · 12.3 s · transcript]" or "[Audio 1 · 12.3 s · description]", and its text follows.
- **Long audio.** When the audio is over the STT model's size limit (catalog `max_input_bytes`, default 25 MB) it is cut into 10-minute segments (§5.1). The segments are transcribed in parallel, then joined.

### 4.8 `documents` — PDF and document input

- **When.** A `{:document, src}` block goes to a target without file input (`accepts?(:file, …)` false).
- **Precedence.** A client's own `file-parser` plugin wins over this polyfill. In lenient mode, this polyfill replaces the implicit `pdf-text` fallback of 04 §25.5 when it is on.

**Options:**

1. **`text`:** static extraction through the `file-parser`'s `pdf-text` engine for PDFs (`max_pages` 1..500, default 100) and UTF-8 decoding for `text/*`, JSON, CSV and Markdown. Other types stay lossy.
   - **The block** becomes "[Document 1 · report.pdf · 12 pages · extracted text]\n<text>".
   - **Errors.** An unparseable PDF is `400 invalid_input` (`file_unparseable`), as in the plugin.
2. **`helper`:** `doc_alias` (a model with `pdf`) is asked to "Transcribe this document to Markdown: keep headings, lists and tables; describe figures and charts in one or two sentences each". The block becomes "[Document 1 · report.pdf · transcription]\n<text>". Documents over the helper's context are split by pages (`max_pages` per call) and joined.

### 4.9 `parallel_tool_calls`

- **When.** `parallel_tool_calls: false` (or `an_msg` `disable_parallel_tool_use: true`) goes to a target without parallel-call control (`gm_gen`). Today it is ignored with `parallel_tool_calls_ignored`.
- **Options:**
  1. **`prompt`:** the static system text "Call at most one tool per reply." This text is in the polyfill system block (§6.3).
  2. **`trim`:** the response keeps only the first tool call. In a stream, later `tool_start` indices and their arguments are dropped; the response gets `ket-warning: polyfill_trimmed_calls=<n>`.
  3. **`both`** (the default).

### 4.10 `tool_choice`

- **When.** Any of these:
  - a forced choice (`required`, `any`, a named tool, Responses `allowed_tools` with `mode: required`) goes to a model with `forced_tool_choice: false`;
  - `allowed_tools` goes to a format without an allowed-set field (`an_msg`, `oa_chat`). `gm_gen` maps `allowedFunctionNames` natively.
  - Today these cases are lossy in strict mode, and clamped to `auto` in lenient mode.
- **Options:**
  1. **`prompt`:** `auto`, plus a text block at the end of the last user message (not the system prompt, because the choice usually changes per turn): "In this reply you must call `<tool>`." or "In this reply you must call one of these tools: …".
  2. **`prompt_retry`** (default `retries` 2, max 5): option 1. When the reply has no qualifying call, it is re-asked with "You must call `<tool>` now." In a stream, text is held back until a tool call starts or the turn ends, so retried text never reaches the client; a qualifying call flushes the held text and streams on.
  3. **`restrict`:** only the allowed tools' definitions are sent, plus option 1's text. This changes the tools prefix and therefore breaks prompt caching for that turn (§6.3); the dashboard says so next to the option.

## 5. Media and helpers

### 5.1 Decoder

- **The binary.** Frames and audio extraction use **ffmpeg** in an LGPL, decode-oriented build (native decoders plus libdav1d, libvpx and libmp3lame; no GPL parts), run as a separate process. Ket does not link it, so AGPL and LGPL do not mix.
- **Where it ships.**
  - **Docker:** the image ships it, pinned by version and SHA-256 in the Dockerfile. It is the latest 8.x release at build time **[verify the version and that the build is LGPL]**.
  - **Single-file binaries (R-25):** they bundle it like workerd and esbuild.
  - **Windows dev:** the `scripts/dmix` image has it too.
- **When it is missing,** the frame and transcript options report `no_decoder` (§3.4) for video. Audio sent to STT without transcoding still works.
- **`Ket.AI.Polyfill.Media`:**
  - **`probe/1`:** duration and streams, from `ffprobe` JSON;
  - **`frames/3`:** one `-ss <t> -frames:v 1` seek per frame, `scale` to `max_px`, MJPEG;
  - **`audio/2`:** mono, 16 kHz, 32 kbit/s MP3, cut into 10-minute segments on request.
- **Process limits.** Processes run under MuonTrap with a wall-time limit of 60 s per job, a CPU limit and an output cap. Input is a temp file under the node's tmp dir, deleted after the job. A job is one per media block; jobs run on a bounded pool (`System.schedulers_online()` div 2).

### 5.2 Helper calls

`Ket.AI.Polyfill.Helper.call(snap, who, alias, ir)` resolves the alias in the env snapshot like `Ket.AI.Internal`. The call is non-streamed and native-format (no polyfills on helper calls, so they cannot recurse), and it is recorded as described in §7.1. A helper failure follows the feature's fallback when it has one, else the request fails with `502 upstream_error` (`details.reason = "polyfill_helper_failed"`, the helper's request id in `details`).

## 6. Caching

### 6.1 Response cache key

- **What goes in.** `Ket.AI.Cache.key` (and the semantic cache's entry filter) gains a `polyfill` term: the sorted list of the features **applied to this request** (from `Polyfill.plan`, pure, computed with the routed target before the cache lookup), each with only its output-changing settings, plus `polyfill_template_version`. By feature:

| Feature | In the key | Left out |
|---|---|---|
| `image_detail` | option | — |
| `json_mode` | option, `check`, `repair` | `retries`, `stream` (a conversion setting, §6.2) |
| `n` | — (n > 1 is not cached, 04 §8.7) | all |
| `file_ids` | — (both options give the model the same bytes) | option |
| `server_tools` | option, `code_runner` | `code_alias`, `code_timeout_ms` |
| `video` | option, `frames`, `max_px` | `fallback`, `describe_alias`, `stt_alias`, prompts |
| `audio` | option | aliases, prompts |
| `documents` | option, `max_pages` | `doc_alias`, prompt |
| `parallel_tool_calls` | option | — |
| `tool_choice` | option | `retries` |

- **What stays out.** Fallbacks and helper model ids are left out (R-39). A fallback that changes the output (for example describe instead of frames on a model without vision) is still a property of the routed target, and the target is in the key.
- **Requests without polyfills** have an empty term, so their keys are unchanged and existing entries stay valid.

### 6.2 Raw entries and re-applied conversion

- **What is stored.** For a polyfilled request, the cache stores the provider's raw answer instead of the client bytes. The entry is `%{raw: true, egress, status, body | chunks, usage, rounds}`:
  - `chunks` are the egress SSE bytes;
  - `rounds` holds every upstream round in order, for tool-loop requests (Ket-run tools, JSON or `tool_choice` retries). Ket-run tool results (searches, code runs) are stored with their rounds; a retried request keeps only the accepted round.
- **A hit runs the response leg again** with the current request's settings: decode the egress body, `Polyfill.respond/3` (for example the `json_output` call becomes the JSON text, now possibly with a different `stream` mode), then encode for the ingress format.
  - A stream hit replays through the stream stage at full speed.
  - The same goes for the semantic cache.
- **Non-polyfilled entries** keep today's client-byte format.
- **Accounting.** The hit costs 0 and reports the original usage as `saved_usage` (04 §8.7).

### 6.3 Upstream prompt caching

Injected text is part of the upstream prompt-cache prefix, so it must be byte-stable from turn to turn:

- **Deterministic text.** Templates are fixed per `polyfill_template_version`, and schemas are canonical JSON (sorted keys). Derived texts and frames come from the derivation cache, so turn 5 sees the same transcript as turn 1. Numbering ("Video 2") counts blocks from the start of the conversation, so it never shifts.
- **Stable positions.**
  - **The system prompt.** Static text goes into one polyfill system block at the start of the system prompt: JSON option 1 and 2, the `parallel_tool_calls` prompt, and the `json_output` naming text for models without a forced choice.
  - **Image detail** text goes right after its image.
  - **Text that changes per turn** goes at the end of the last user message: the `tool_choice` text and retry turns. Earlier turns never change.
- **Anthropic `cache_control`.** The client's markers stay on their blocks. Ket adds no breakpoints (the four-breakpoint limit is unchanged), and the polyfill system block lies before the first marker, so it is inside every cached prefix.
  - **The `json_output` tool** is appended after the client's tools. A client marker on its last tool still covers the same prefix, but turning JSON mode on or off between turns changes the tools segment and so invalidates the system and message cache of that turn. The JSON-mode guide says to keep JSON mode stable across a conversation.
  - **Option `restrict` of `tool_choice`** changes the tools segment on purpose (§4.10).
- **OpenAI `prompt_cache_key`** is passed through unchanged, on every fan-out call too. `warm_parallel` exists so that the `n − 1` calls read the prefix that call 0 wrote.
- **Gemini** implicit caching sees the same stable prefix. Explicit `cachedContents` (#77) are built from the polyfilled IR, so the injected text is in the cached content.
- **File-id uploads** keep one upstream id per `(file, provider, key)` until it expires, so the prefix does not change between turns. A re-upload after expiry costs one prefix miss. `inline` never changes.
- **Media URLs.** A URL fetched again gives the same bytes and therefore the same cached derivations (keyed by content hash), unless the content changed.

### 6.4 Derivation cache

The `ai_file_parse_cache` table (key `(sha256, engine)`) gains these engines:
- `frames:<n>:<max_px>`: the value is a JSON list of object keys in `Ket.Storage` under `<org>/<prj>/<env>/ai-polyfill/`, one JPEG each;
- `transcript:<model>`;
- `describe:<model>:<prompt sha1>`;
- `doc_helper:<model>:<prompt sha1>:<max_pages>`;
- `probe`: the duration and streams.

A new column `data` (JSON, nullable) holds frame keys and probe results. Rows are read while younger than `cache_days` (1..30, default 7, env setting §3.1) and pruned daily by the existing `Ket.AI.Jobs.FileParsePrune`, which also deletes the frame objects.

- **Cache hits.** A hit makes no helper call and writes no helper row. The parent's `polyfills` entry gets the suffix `+cached`.
- **Concurrency.** Two concurrent requests for the same media share one computation: a per-key lock on the node, then a read of the row.
- **Privacy.** Derived text is user content. It is not tied to an end user, so DSR erasure cannot find it; the guide says so, and the short `cache_days` and Op `ai_polyfill_cache.purge` (§8) are the controls. Requests whose end user opted out (04 §12) still use the cache, as the file parser already does, because without it the prefix would change every turn.

## 7. Accounting and logging

### 7.1 Helper rows

- **One row per helper call.** Each helper call (describe, transcript, document helper, code helper) is its own `ai_requests` row:
  - `origin: ket_feature`, `purpose: polyfill`;
  - properties `parent_request_id` (the existing convention of guardrail and judge calls), `polyfill` (`video:describe`, …) and `parent_attempt`.
- **Spend and budgets.** The rows count toward the env's spend and, when the parent was made with a `vk` key, toward that key's budgets and rate limits. A client cannot get unbudgeted model calls by sending media.
- **Other calls are not helper rows:**
  - Fan-out calls (§4.3), JSON and `tool_choice` retries, and the main model's tool-loop rounds are the request's own calls. They are on the parent row (summed usage, `attempt_log`, the rounds of #310).
  - JavaScript code runs are tool calls (`ai_tool_calls`, #310) with their CPU milliseconds, and are not model rows.

### 7.2 The parent row

New `ai_requests` columns on ClickHouse, DuckDB and Doris (parity, ch-row-policy):
- `polyfills Array(LowCardinality(String))`: applied features as `<feature>:<option>[+cached]`, in pipeline order;
- `polyfill_requests UInt16`: helper calls;
- `polyfill_cost_micros UInt64`: the helper calls' summed cost.

The request event and `ai_requests.get` carry them, and the request log filters on `has(polyfills, …)`. The parent's own `cost_micros` stays the main model's cost. The spend views add `polyfill_cost_micros` as its own series, so nothing is counted twice.

### 7.3 Response

- **The header (`send_header`, default on).** The response carries `ket-polyfilled: json_mode=tool, video=frames+cached, n=parallel`.
  - **Streams** send it with the response headers. Features applied only on the response side (`parallel_tool_calls` trim) are named by their warning at the end.
  - **Unavailable options** are always reported by `ket-warning`, whatever this setting says.
- **The cost (`count_cost`, default on).**
  - **On:** the HTTP response's accounting fields (04 §25.4, #165: `usage.cost`, `cost_details`) include the helper calls' cost. `cost_details.polyfill_cost` names that part, and `usage.polyfill_tokens: {input, output}` gives the helpers' tokens.
  - **Unchanged either way:** the format's own token fields (`prompt_tokens`, `input_tokens`, …) stay the main model's, because SDKs use them for context-window arithmetic.
  - **Off:** the response shows only the main model's cost. The helper rows still exist and still count toward spend and budgets.

### 7.4 Logs and telemetry

- **The upstream body.** At `full`, the stored upstream body is the polyfilled one, so the injected text, tools and frames are visible. Images and frames follow the media storage settings (04 §24.8).
- **Telemetry.** The `[:ket, :ai, :request]` metadata gains `polyfills`, `polyfill_requests` and `polyfill_cost_micros`. Ket's own time spent in `Polyfill.prepare/3` (media jobs, helpers, uploads) is the new measurement `polyfill_us`, and it is not counted in `overhead_us`, because it is model or decoder time the owner chose.
- **Spans.** The trace (13) gets one span per polyfill step (`ai.polyfill.<feature>`).

## 8. Ops

Every setting is reachable through the Op registry, so it is in REST, MCP and the agent's tools (R-3):

| Op | Permission | Route | What |
|---|---|---|---|
| `ai_settings.get` / `ai_settings.update` | `ai:read` / `ai:admin` | existing env AI settings routes | gain the `polyfill` object of §3.1 (partial updates merge per feature) |
| `ai_catalog.override` / `ai_catalog.get` | `ai:admin` / `ai:read` | existing | the `polyfill` field of §3.2 (`merge: true` keeps other fields; `state` and features are validated against the feature registry) |
| `ai_polyfill.features` | `ai:read` | `GET /api/v1/ai/polyfill/features` | the feature registry: ids, numbered options, sub-settings as JSON Schema with defaults, the formats and capabilities each feature covers, prerequisites |
| `ai_polyfill.resolve` | `ai:read` | `POST /api/v1/environments/:env_id/ai/polyfill/resolve` | input: `model` (alias or `<provider>/<model>`), optional `override` (header text or body object), optional `ingress` format; output: the resolved settings per target of the alias with the source of each value and the availability reasons |
| `ai_polyfill.test` | `ai:admin` | `POST /api/v1/environments/:env_id/ai/polyfill/test` | input: a chat body, model, ingress format, optional override, `live` (default false); output: the plan (`polyfills`), the upstream body per target (frames as thumbnails), the helper calls it would make; `live: true` runs them and the upstream call and returns the client response (rows are recorded, purpose `polyfill_test`) |
| `ai_polyfill_cache.stats` | `ai:read` | `GET /api/v1/environments/:env_id/ai/polyfill/cache` | derivation-cache rows, bytes and hits per engine kind; `ai_file_uploads` mappings per provider |
| `ai_polyfill_cache.purge` | `ai:admin` | `DELETE /api/v1/environments/:env_id/ai/polyfill/cache` | by engine kind, sha256 or age; `uploads: true` also deletes the provider files and mappings |

Script API: `ai.complete({polyfill})` takes the §3.1 shape. The AI request hooks' request object gets a polyfill setter; it lands in both `.d.ts` copies with #384 (03 §7), and the hook catalog is unchanged.

## 9. Dashboard (08, `apps/web/DESIGN.md`)

- **Env AI settings → Polyfills section.**
  - **Controls.** A switch for "Polyfill LLM API feature support", then three checkboxes: "Allow setting polyfill per request", "Send polyfilled header", and "Count polyfill cost and tokens in the HTTP response cost". "Derivation cache" days sits below them.
  - **Feature list.** One row per feature with its name and a Select: Disabled, then the numbered options. The option's sub-settings open under the row:
    - number inputs with their ranges;
    - segmented controls for `stream`, `check` and `fallback`;
    - the existing alias picker for helper aliases, filtered to aliases whose models have the needed capability or kind.
  - **Unavailable options.** A row whose option is unavailable on this node (ffmpeg missing, no search engine) shows a warning chip with the reason, from `ai_polyfill.resolve`. There are no descriptions under rows, and no page description (owner rule).
- **Model sheet → Polyfills tab** (catalog model detail).
  - **State.** A segmented control: Inherit, Disabled, Custom.
  - **Features.** Under Custom, each feature's Select starts with "Inherit (env: 1 · Prompt instruction)", then Disabled and the options. Under Disabled, the feature rows stay visible and greyed out, keeping their values, so switching back restores them.
  - **Preview.** A "Test" button opens the `ai_polyfill.test` preview with a sample body.
- **Request log.**
  - A "Polyfills" chip list on the request detail;
  - a "Polyfill calls" list of helper rows, linked both ways;
  - a filter for `purpose = polyfill` and for each polyfill;
  - the polyfill cost as its own line in the cost breakdown.
- **Playground.** A polyfill override panel, shown only when `allow_request_override` is on or the member is `ai:admin` (the playground sends the override as a trusted source).
- **Parameter support docs page.** It renders `:poly` cells as "polyfill: `<feature>`" chips, linked to the guide.
- **Tests.** Vitest runs against the mocked API. Screenshot reviews are light and dark at 1280 and 1024.

## 10. Data model summary

- **App DB** (Postgres, SQLite, Turso):
  - the new table `ai_file_uploads` (§4.4), with no id prefix (composite key);
  - `ai_file_parse_cache.data` (JSON, nullable);
  - env `settings.ai.polyfill` and catalog override `polyfill` live in JSON columns that already exist.
- **Analytics.** `ai_requests.polyfills`, `polyfill_requests` and `polyfill_cost_micros` (§7.2), on all three backends.
- **Catalog.**
  - New capabilities: `json_object`, `code_execution`, `web_fetch`, `candidates`, `media_resolution_part`.
  - New matrix flag: `candidates`.
  - The shipped rows are filled from vendor docs **[verify]**, and the OpenRouter sync maps `structured_outputs` and `response_format` in `supported_parameters` to `json_schema` and `json_object`.
- **Objects.** Frame JPEGs under `<org>/<prj>/<env>/ai-polyfill/`.

## 11. Test plan (mocked providers only)

- **Resolution.** Property tests over env × model × request × `allow_request_override`:
  - the precedence of §3.4;
  - last configured options surviving state switches;
  - presets, rules and scripts bypassing the gate;
  - the ignored-override warning;
  - a fallback attempt resolving its own target.
- **Request goldens** under `server/test/fixtures/ai/translate/request/polyfill/<feature>/<ingress>_to_<egress>_<option>.json`, for every feature, option and egress format where it applies, including strict-mode cases. A covered feature passes; one that stays lossy (option off, unavailable) is the same `400` as today, with the new message.
- **Response goldens.**
  - Non-streamed: the `json_output` conversion for options 3 and 4 in each ingress format, wrapped and unwrapped schemas, mixed client calls, `n` merges, and server-tool blocks rendered per ingress.
  - Byte-level SSE goldens: JSON tool `content` and `buffer` modes, `tool_visible`, `n` interleaving with re-indexed choices, `parallel_tool_calls` trim, `tool_choice` held text, and server-tool progress.
  - SDK parse checks reuse the recorded SDK fixtures of #306.
- **Mock provider (`bench/mock-provider`) sequences.**
  - Files APIs: OpenAI, Anthropic and Gemini upload, OpenAI and Anthropic download, Gemini expiry, a `404` leading to a re-upload.
  - STT and describe helpers.
  - The code helper's native result.
  - JSON retry rounds up to the limit.
  - `warm_parallel` timing: calls 1..n−1 start only after call 0's first token.
- **Media.** A checked-in 3-second MP4 with an audio track (under 100 KB), a silent WebM and a 2-second WAV. Frame timestamps, scaling, and the label texts byte for byte. Missing ffmpeg gives `no_decoder`. Timeouts and the output cap. These run in the `dmix` image on Windows.
- **Caches.**
  - The key includes and excludes per the table of §6.1.
  - A raw entry replays with a different `stream` mode.
  - Semantic entries are filtered by fingerprint.
  - Derivation rows are reused, with a single computation under concurrency, and pruned with their objects.
  - **Prefix stability:** two consecutive turns of a conversation (JSON options 1–4, video frames and transcript, image detail, tool choice) produce upstream bodies whose bytes match up to the client's last cache marker (Anthropic) or the previous turn's end (OpenAI and Gemini).
- **Accounting.**
  - Helper rows with `purpose = polyfill` and their parent link.
  - The parent's `polyfills` and costs.
  - `vk` budgets charged for helpers.
  - The `ket-polyfilled` header on and off.
  - The `count_cost` response fields on and off.
  - Three-backend parity and the ch-row-policy check.
- **Ops.** Input validation, REST and MCP exposure (registry tests), the `ai_polyfill.test` dry run making no upstream call, and the purge deleting provider files through the mock.

## 12. Docs (markdown, R-4)

- **The guide** `docs/ai/polyfills.md` covers:
  - the setting levels and resolution;
  - one section per feature with its options, the exact rewrite and an example in each client format;
  - strict vs lenient;
  - the cache and prompt-cache rules, including "keep JSON mode stable across a conversation";
  - accounting and the header;
  - privacy of derived text;
  - ffmpeg licensing and where it ships.
- **Updated pages.** The "Parameter support" page renders `:poly`, and the AI settings and catalog override references gain the fields.

## 13. Risks and open questions (defaults chosen)

1. **Option 4's "definitions shown".** We read it as: the client sees the `json_output` call and gets the JSON as the final text, and the injected definition is visible in the request log. If the owner wants the definition in the response, a body field would be needed; it is not planned.
2. **Model level is per project.** It lives in the catalog override, which is per project; there is no per-env model override.
3. **Request-level sources other than clients** (presets, rules, scripts, the playground for admins) bypass `allow_request_override`.
4. **`count_cost` default on, `send_header` default on, master flag default off.**
5. **`count_cost` adds helper tokens in `usage.polyfill_tokens`**, never in the format's own token fields.
6. **Fan-out calls and retries are always in the response cost** (they are the request's own calls), whatever `count_cost` says.
7. **JSON retry exhaustion returns the last answer with a warning**, not an error.
8. **`n` failure is all-or-nothing** after one retry per call, and `max_n` defaults to 8 (up to 16).
9. **`image_detail` also applies to Anthropic**, with option 1 only.
10. **ffmpeg ships in the image** (LGPL build, separate process). Without it, the frame and transcript options are unavailable for video, and the configured fallback is not used in their place.
11. **Media and download caps:** 100 MB per video or file, 200 MB per request, at most 3 h of video for frames and transcripts.
12. **Derivation cache rows** are kept 7 days by default (1..30) and are not DSR-erasable by user.
13. **Helper calls count toward the `vk` key's budgets.**
14. **Ket-made server-tool blocks** use id prefixes `srvtoolu_ket` and `ket_`, and are cleaned from history.
15. **Gemini file ids cannot be downloaded**, so a Gemini file id sent to another provider is `400 invalid_input`.
