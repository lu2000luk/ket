# 25 — Support, business knowledge, AI clusters and MCP analytics

Status: v1 plan · 2026-12-04. Owner ruling R-44 (10-decisions Part 2). Roadmap **Milestone N · Support & knowledge** (09, #500–#537), built after K, L and M. This file is binding for the support inbox (tickets, intake channels, SLAs, routing, the AI support agent and the help center), business knowledge (libraries, sources, chunk and vector storage in the analytics backend, hybrid retrieval and its exposure), AI clusters (topic grouping of AI traffic) and MCP analytics (how AI agents use the customer's MCP server). Where it disagrees with 06 §3 (the feedback inbox), 07 A11 ("no vector DB in v1"), 16 §5 (the Ket-managed tools) or 12 §2.3 (integration capabilities), this file wins; those sections point here.

Why a new file: R-44 groups four features that share machinery. Support needs knowledge for its AI agent and help center; knowledge needs the AI proxy's embedding and rerank kinds and the analytics backends; AI clusters reuse the feedback clustering of #91 and serve support topics, unanswered questions and MCP intents; MCP analytics clusters intents with the same engine. Each touches 06, 07, 12 and 16 at once.

Vendor and backend facts below come from public docs as known on 2026-12-04. Facts not re-checked against the current docs are marked **[verify]**; the build row confirms them and records fixtures before it lands.

**Hook ids in this file are written in bold, not as code**, until their build rows add them to `packages/script-types/hooks.json`: the plan-registry check (01 §3.4) reads every code span that looks like a hook id (16 has the same rule). The type sketches are `ts nocheck` blocks for the same reason; the authoritative `.d.ts` (03 §7) changes with the build rows.

## 1. Goals and non-goals

Goals

- **G1 One inbox.** Feedback, support conversations, survey comments and crash-dialog reports land in one inbox of tickets with conversations, replies, internal notes, assignees, statuses, tags, priorities and canned replies. Feedback is one ticket type; triage, clusters, surveys and NPS stay.
- **G2 Every channel.** End users reach support through the web widget (chat), email, Slack (with Slack Connect), Microsoft Teams, Discord, Telegram and WhatsApp; replies go back where the user wrote, in the same thread.
- **G3 Service levels.** SLAs with business hours, rule and round-robin routing, and escalation alerts on the H alerting (#232).
- **G4 AI first, human always.** An AI agent answers first from business knowledge with citations, hands off to a human, and drafts replies for members.
- **G5 A help center** built from articles, public or for signed-in end users, with search and "Ask AI".
- **G6 Business knowledge.** Libraries fed by website crawls, files, pasted text, git repositories and resolved tickets; chunks and embeddings in the analytics backend (ClickHouse, DuckDB, Doris); hybrid BM25 + vector retrieval with an optional reranker; per-library access scopes, chunk settings, usage, unanswered questions and a playground.
- **G7 Knowledge everywhere.** An MCP endpoint per library, a `ket_knowledge` server tool on the AI proxy, `utils.knowledge` in scripts, Ket's own agent and the support agent, all with citations.
- **G8 AI clusters.** AI traces and generations grouped by topic per env, by embeddings + clustering or by LLM classification, with per-cluster cost, latency, error rate, eval scores and feedback, trends, drill-down and a request-log filter.
- **G9 MCP analytics.** Calls to the customer's MCP server captured four ways (SDK middleware, a Ket proxy, OTel spans, Ket-hosted servers) and shown as tools and failures, intents, agent sessions with funnels and paths, linked to the end user's page.
- **G10 Every feature is an Op** (R-3): REST, MCP, the agent and scripts use the one registry.

Non-goals

- No separate CRM or contact database beyond `support_contacts` for requesters that are not identified users (§10.3).
- No voice or phone channel, no SMS channel (SMS stays Later, #133).
- No JavaScript rendering in the crawler (no headless browser); pages that need it can be fetched through a J search engine with a fetch capability (§4.1).
- No separate vector database: vectors live in the configured analytics backend (§6). This replaces 07 A11.
- No AI summaries of session replays (owner ruling for M).
- No live vendor accounts in tests: fake vendor servers only (R-1 build rules); no benchmarks run by agents (owner rule); budgets are design targets.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| Feedback inbox, triage, clusters, surveys | 06 §3, #90/#91: `Ket.Feedback.Inbox`, `.Triage`, `.Clusters`, `.Surveys`; `feedback`, `feedback_clusters` (`fcl_`), CH `feedback_texts` | becomes the ticket inbox (§10); clustering is generalized into `Ket.Clusters` (§17) |
| Feedback widget | `@ket/ui/feedback`, `@ket/js` `ket.feedback.*` (#90), custom UIs (R-38, #377) | gains the Messages tab (§12.1) |
| File parser | `Ket.AI.FileParse` (`server/lib/ket/ai/file_parse.ex`, #163): `pdf-text`, `ocr`, parse cache | file sources (§4.2); gains DOCX, CSV, HTML, MD extractors |
| Embedding and rerank kinds | 04 A17, §24, #140: aliases of kind `embedding` and `rerank`, `/ai/v1/rerank` | chunk embeddings and the optional reranker (§7) |
| Internal AI calls | `Ket.AI.Internal` (budgets, logging, `purpose`) | embeddings, naming, classification, agent answers |
| Tool loop | 16 §5, #305–#307: `Ket.AI.ToolLoop`, `ket_search` | `ket_knowledge` is a second Ket-handled tool (§8.2) |
| MCP server | 07 §4, #108/#109: `Ket.MCP` transport, `Ket.OAuth` | per-library MCP endpoints (§8.1) and Ket-hosted customer servers (§18.4) |
| Agent | 07 §5, #110: core toolset, project brief, `docs_search` BM25 | adds `knowledge_search` with citations (§8.4) |
| Integrations framework | 12 §2, #230: kinds, installs, vault, inbound endpoints | email inbound and chat-app kinds (§12.2–§12.3) |
| Messaging email | #116 and the G email providers (plan/g, R-28) | outbound email replies (§12.2) |
| Alerts | 12 §4, #232: rules, incidents, channels | SLA escalation (§13.4) |
| OTLP receiver | 12 §6.2, #235: `otel_spans` on three backends | MCP spans (§18.3) |
| Forges | 14, #265: `Ket.Forges` GitHub, GitLab, Bitbucket, Gitea, Forgejo; 03 §21 project repo | git knowledge sources (§4.3) |
| Session replay | R-43 (Milestone M): recordings, triggers with a pre-buffer | replay attached to widget conversations (§12.1) |
| Analytics backends | 11, #191–#198: `Ket.Analytics` dialect, parity | every new analytics table (§6, §22) |

# Part A — Business knowledge

Built first: the support agent, the help center and the agent tools read from it.

## 3. Model

- **Library** (`knowledge_libraries`, `kbl_`): a named, env-scoped collection with its own settings and access scope. Slug unique per env. A library can be copied to another env (`knowledge_libraries.copy`: copies sources and settings, then indexes there; chunks are never shared across envs, so row policies stay per env).
- **Source** (`knowledge_sources`, `kbs_`): where documents come from (§4). Kind, config, schedule, status, last run, counts, error.
- **Document** (`knowledge_documents`, `kbd_`): one fetched unit (a page, a file, a repo file, a ticket, an article, a pasted text). `uri`, `title`, `content_hash` (sha256 of the normalized markdown), `etag`/`last_modified`, `status` (`pending`, `indexed`, `skipped`, `failed`, `deleted`), `chunks`, `tokens`, `language`, `metadata` (JSON, filterable), `subject_user_id` (tickets only, for DSR), `version`.
- **Chunk** (analytics `knowledge_chunks`, external id `kbc_`): a span of a document with its text, heading path, embedding and BM25 terms (§6).

Library settings (Op `knowledge_libraries.update`; defaults in brackets):

| Setting | Values |
|---|---|
| `chunking.size_tokens` | 64..2048 [512] |
| `chunking.overlap_tokens` | 0..50 % of size [64] |
| `chunking.splitter` | `markdown` (headings, then paragraphs, then sentences) [default], `recursive`, `sentence`, `fixed` |
| `embedding_alias` | an alias of kind `embedding` [the env alias `embeddings`]; changing it re-embeds every chunk (a new index version, §5.4) |
| `reranker_alias` | none [default], an alias of kind `rerank`, or a chat alias used as an LLM reranker |
| `retrieval` | `mode` `hybrid` [default] \| `vector` \| `bm25`; `top_k` [8, max 50]; `candidates` per arm [50, max 200]; `rrf_k` [60]; `weights` `{bm25: 1, vector: 1}`; `min_score` [0.25 of the fused scale, §7.2] |
| `bm25` | `language` [`auto`], `k1` [1.2], `b` [0.75] |
| `access` | `private` [default: members and keys allowed by scope], `public` (anonymous read through the library's MCP endpoint and the help center, rate-limited) |
| `answer` | `alias` (chat alias for `knowledge.answer`) [env `knowledge_answer`], `prompt` (managed prompt `prm_`), `citations` `inline` [default] \| `footnotes` \| `none` |

## 4. Sources

Every source kind fetches documents, normalizes them to markdown and hands them to the indexer (§5). A run is a `knowledge` Oban job; runs, counts and errors show per source.

### 4.1 Website crawl (`web`)

- Config: `url` (start URL), `max_pages` [200, cap 10 000], `scope` `prefix` [default: only URLs under the start URL's path] \| `host` \| `domain`, `include`/`exclude` globs, `max_depth` [10], `sitemap` `auto` [default: read `robots.txt` Sitemap lines and `/sitemap.xml`, follow sitemap indexes, then crawl links] \| `only` \| `off`, `respect_robots` [on], `user_agent` [`KetBot/<version> (+<instance URL>)`], `rate` [2 requests/s per host], `headers` (vault-stored, for docs behind a header or Basic auth), `fetcher` `ket` [default] \| `<search engine install>` (a J engine with a fetch capability such as Firecrawl, 16 §3.2, for pages that need JavaScript).
- Fetching through `Ket.Egress` (SSRF rules of 12 apply; private networks allowed by default per OD-29, switchable). HTML is reduced to the main content (readability-style boilerplate removal: nav, footer, cookie banners; `<main>`/`<article>` preferred) and converted to markdown with headings, lists, tables and code kept; `<link rel=canonical>` dedupes; `noindex` meta is honoured with `respect_robots`.
- PDF, DOCX, CSV and text URLs go through the file parser (§4.2).
- Refresh: `schedule` (cron, [weekly]); conditional GET with `ETag`/`Last-Modified`; an unchanged `content_hash` re-indexes nothing; pages gone (404/410 twice, or absent from the sitemap and unreachable) are deleted from the index; "Refresh now" Op.
- Sitemap `lastmod` orders the crawl (newest first) so `max_pages` keeps the freshest pages.

### 4.2 Files and text (`file`, `text`)

- Files are uploaded (≤ 50 MiB each, ≤ 2 GiB per library) to object storage (`knowledge-files`) and parsed by `Ket.AI.FileParse`: PDF (`pdf-text`, falling back to `ocr` with the env's OCR model when a page has no text layer), DOCX (new extractor: `word/document.xml` paragraphs, headings by style, tables to markdown), CSV/TSV (each row a record rendered as `key: value` lines; option `rows_per_chunk`), Markdown, plain text, HTML. The parse cache keys stay `sha256 + engine`.
- Pasted text (`text`): a title and markdown body, edited in place; each save is a new document version.
- Zip upload expands into one document per file (≤ 2 000 files).

### 4.3 Git repositories (`git`)

- Repositories through the forge integrations of R-32 (`Ket.Forges`: GitHub, GitLab, Gitea, Forgejo, Bitbucket) or the project's own Ket repository (03 §21).
- Config: `install` or `ket_repo`, `repo`, `ref` [default branch], `paths` globs [`**/*.{md,mdx,markdown,txt,rst,adoc}`], `exclude`, `code` [off; when on, source files are indexed as fenced code chunks with the file path as heading], `max_files` [5 000].
- Indexing is incremental by commit: the forge's compare API (or the local repo diff) yields changed paths; push webhooks (forge or Ket repo `git.pushed`) trigger a run; polling every hour otherwise. Citations link to the file at the commit on the forge's web UI.
- MDX is reduced to markdown (JSX components dropped, their text children kept); front matter becomes document metadata.

### 4.4 Resolved support tickets (`tickets`)

- Opt-in per library. Takes tickets in `solved`/`closed` with at least one public member reply, optional filters (types, tags, channels, minimum CSAT, age).
- Each ticket becomes one document: the requester's question and the accepted answer (member replies; internal notes never), PII-masked by `Ket.Compliance.PII.scrub(text, :knowledge)` with the env policy plus requester name, email, phone, order-like numbers and URLs with tokens replaced by placeholders. Option `condense` [on]: a chat alias rewrites the thread into a neutral Q&A pair before indexing (the masked text is what the model sees).
- `subject_user_id` is kept on the document and its chunks so a DSR erase removes them (§25). A reopened or erased ticket removes its document.

### 4.5 Help center and scripts

- `help_center` (automatic): each published help center has a hidden library source over its articles (§15); a publish re-indexes that article.
- `script`: documents supplied by a script source (**knowledge.source(kind).fetch**, §21.2) for anything else (a CMS, Notion, a database), with incremental cursors.
- `api`: documents pushed through `knowledge_documents.upsert` (REST, scripts, MCP) with caller-chosen `uri`.

## 5. Indexing pipeline (`Ket.Knowledge.Indexer`)

### 5.1 Steps

Per document: fetch → normalize to markdown → **knowledge.beforeIndex** manipulator hooks (may rewrite, add metadata or drop) → hash compare (unchanged: done) → chunk → embed → write new chunk version → tombstone the old version → update BM25 statistics → mark `indexed`.

### 5.2 Chunking

- `markdown` splitter: split on headings (each chunk carries the heading path, e.g. `Billing › Refunds › Partial refunds`, prepended to the embedded text and stored separately), then paragraphs, then sentences, packing up to `size_tokens` with `overlap_tokens` carried from the previous chunk; code blocks and tables are never split mid-row when they fit.
- Token counts use the embedding alias's tokenizer when the catalog names one, else bytes/4.
- Each chunk stores `ord`, `char_start`, `char_end` for citations that highlight the span.

### 5.3 Embeddings

- Batched through `Ket.AI.Internal` (`purpose = "knowledge_embed"`, up to 128 inputs per call or the provider limit), logged and budgeted like any AI call; a per-env daily cap (`knowledge.embed_daily_tokens`) pauses indexing with status `paused_budget`.
- Vectors are L2-normalized before storage, so cosine distance equals `1 − inner product` on every backend (§6.2).
- Dimensions are fixed per index version (taken from the first response); a mismatch fails the run.

### 5.4 Versions and re-indexing

- A library has an `index_version`. Changing the embedding alias, the splitter or the chunk size starts a background re-index into `index_version + 1`; retrieval keeps reading the old version until the new one completes, then switches atomically (one settings write) and the old rows are deleted.
- Deleted documents write tombstone rows (`deleted = 1`) in the same version so reads exclude them before merges.

## 6. Storage on the analytics backends

This replaces 07 A11: Ket keeps vectors in the analytics backend chosen at install (R-25), not in a separate vector database.

### 6.1 Tables (ClickHouse, DuckDB and Doris; parity per 11 §4)

`knowledge_chunks` (CH `ReplacingMergeTree(version)`; DuckDB table with the writer's upsert; Doris Unique Key model):

| Column | Type (CH) | Notes |
|---|---|---|
| `env_id`, `library_id`, `index_version` | UUID, UUID, UInt32 | sort key prefix `(env_id, library_id, index_version, document_id, ord)` |
| `source_id`, `document_id`, `chunk_id`, `ord` | UUID ×3, UInt32 | `chunk_id` UUIDv7 (`kbc_`) |
| `title`, `heading_path`, `uri` | String ×3 | citation fields |
| `text` | String `CODEC(ZSTD(3))` | the chunk |
| `char_start`, `char_end`, `tokens` | UInt32 ×3 | |
| `terms` | Array(String) | Ket-tokenized BM25 terms (§6.3) |
| `term_count` | UInt32 | document length for BM25 |
| `embedding` | Array(Float32) | normalized; empty for `bm25`-only libraries |
| `metadata` | String (JSON) / Map | filterable keys |
| `subject_user_id` | UUID (zero default) | tickets only |
| `deleted`, `version` | UInt8, UInt64 | tombstones and replacing version |

`knowledge_term_stats` (CH `SummingMergeTree`, DuckDB/Doris aggregate tables maintained by the writer): `(env_id, library_id, index_version, term) → df`, plus a per-version row with `doc_count` and `total_terms` for the average length.

Headers for ch-row-policy on both: `-- ket:sql_exposed: true` (SQL editor views filter by env) and `-- ket:dsr subject_columns=subject_user_id` for `knowledge_chunks`, `-- ket:dsr exempt=aggregate` for `knowledge_term_stats`.

### 6.2 Vector search per backend

| Backend | Exact (always) | Approximate index | Notes |
|---|---|---|---|
| ClickHouse ≥ 25.8 | `cosineDistance(embedding, {q:Array(Float32)})` or `dotProduct` on normalized vectors, `ORDER BY … LIMIT candidates` with the library prefix in `WHERE` | `INDEX … TYPE vector_similarity('hnsw', 'cosineDistance', <dims>)` per table version **[verify: GA status on 25.8 LTS, the `ORDER BY distance LIMIT n` pattern the index serves, and the settings that keep filters exact]** | the index is optional per library (`ann: auto`); `auto` turns it on above 200 000 chunks |
| DuckDB (embedded) | `array_cosine_distance(embedding::FLOAT[<dims>], ?::FLOAT[<dims>])` (core array functions) **[verify: fixed-size `FLOAT[n]` casts from lists in duckdbex]** | `vss` extension HNSW index **[verify: extension loading in the bundled duckdbex build, and whether `hnsw_enable_experimental_persistence` is safe; default: no index, exact scan]** | DuckDB is the single-container test backend; exact scan is the default |
| Doris | `cosine_distance(embedding, [...])` / `inner_product` array functions **[verify: names and availability on the supported Doris version]** | Doris ANN index (`USING ANN`, HNSW, `inner_product`/`l2_distance` metrics, 4.0+) with `*_approximate` functions **[verify: version, DDL and metric names]** | normalized vectors make `inner_product` equal cosine ranking |

The dialect module (`Ket.Analytics.Dialect`) renders the query; the analytics-dialect check keeps ClickHouse-only tokens out of other modules. Without an approximate index, a library is limited to 200 000 chunks (design target for an exact scan under the §26 latency; not measured).

### 6.3 BM25

- **Portable baseline on all three backends.** Ket tokenizes once (Unicode word segmentation, lowercase, accent folding, stopwords and the Snowball stemmer for the library language **[verify an MIT/Apache Elixir stemmer at build time; else no stemming]**) and stores `terms`. A query computes, per query term `t` with `df` from `knowledge_term_stats`: `idf(t) · tf · (k1+1) / (tf + k1 · (1 − b + b · term_count / avg_len))`, where `tf` is `countEqual(terms, t)` (CH), `list_count(list_filter(terms, x -> x = t))` (DuckDB) or `array_count(x -> x = t, terms)` (Doris), rendered by the dialect. A prefilter `hasAny(terms, [...])` (CH with a `bloom_filter` index on `terms`; DuckDB `list_has_any`; Doris `arrays_overlap`) keeps the scan small.
- **Native acceleration (optional, per backend, behind the same Op):** ClickHouse text index **[verify: the `text` index type and its status on 25.8]**; DuckDB `fts` extension (`match_bm25`) **[verify: the index must be rebuilt after writes; default off]**; Doris inverted index with `MATCH_ANY` and BM25 scoring **[verify version]**. A golden test keeps native and portable rankings equal on the fixture corpus within a tolerance.

## 7. Retrieval (`Ket.Knowledge.Search`)

### 7.1 Search

`knowledge.search {libraries, query, top_k?, mode?, filters?, rerank?, include_text?}`:

1. Resolve allowed libraries: requested ∩ the actor's library scope (§8.5); none left → `403 forbidden` with `details.libraries`.
2. Embed the query (one internal call, cached 10 min by `sha256(alias, query)`).
3. Run the BM25 arm and the vector arm in parallel per library (`candidates` each), with `filters` on `source_id`, `document_id`, `metadata` keys and `uri` prefix.
4. Fuse with Reciprocal Rank Fusion (`Σ w / (rrf_k + rank)`), normalized to 0..1 against the best possible score.
5. Optional rerank of the top `max(top_k·3, 20)`: an alias of kind `rerank` through `/ai/v1/rerank`'s internal path, or a chat alias asked for a relevance score per passage (JSON, batched).
6. Drop below `min_score`; collapse adjacent chunks of one document (option `merge_adjacent` [on]); return `top_k`.

Each hit: `chunk_id`, `library`, `document_id`, `title`, `heading_path`, `uri`, `text` (with `include_text`), `char_start`/`char_end`, `scores {bm25, vector, fused, rerank?}`, `rank`. Every call writes a `knowledge_queries` row (§9.1).

### 7.2 Answer

`knowledge.answer {libraries, question, alias?, history?, top_k?, stream?}`: search, then a chat call with the library's answer prompt, the passages numbered, and the instruction to cite with `[n]` and to answer `NO_ANSWER` when the passages do not support an answer. The response: `answer`, `citations [{n, chunk_id, title, uri, heading_path}]`, `answered` (false on `NO_ANSWER` or no passage above `min_score`), `usage`. Anthropic targets receive the passages as `search_result` content blocks so Claude cites natively **[verify block support per model, as 16 §5.5]**. Streaming answers use the 04 SSE shape plus a final `event: ket.citations`.

### 7.3 Fetch

`knowledge.fetch {id}` with a `kbc_` id returns the chunk with its neighbours; with a `kbd_` id the whole normalized document (≤ 1 MiB, paged above).

## 8. Exposure

### 8.1 MCP endpoint per library

- `POST /mcp/knowledge/<env_slug>/<library_slug>` on Ket's MCP transport (`Ket.MCP`, 07 §4.3; protocol revisions as 07 A2).
- Tools: `search {query, top_k?}` → results with ids, titles, URLs and snippets; `fetch {id}` → full text and metadata. The shapes follow the search/fetch convention that ChatGPT connectors and deep research expect **[verify the current field names: `results[{id, title, url, text}]` for search and `{id, title, text, url, metadata}` for fetch]**. Results also come as MCP `resource_link` content to `ket://knowledge/<kbl>/<kbd>` resources.
- Auth: Ket's OAuth (07 §4.10) with the scope `knowledge:read` and the grant's library list, or a `pat`/`sat`/`sk` key with surface `mcp` and a library scope; `public` libraries need no token (rate limit §26). Protected-resource metadata advertises the per-library resource URL (RFC 8707 audience binding).
- A per-library "Connect" panel generates client configs (Claude, ChatGPT, Cursor, VS Code, generic JSON).

### 8.2 `ket_knowledge` on the AI proxy

A second Ket-handled tool on the J tool loop (16 §5), same request shapes as `ket_search`:

| Client format | Entry |
|---|---|
| OpenAI Chat / Responses | `tools: [{"type": "ket_knowledge", "libraries": ["docs"], "max_uses": 3, "top_k": 6}]` |
| Anthropic Messages | `tools: [{"type": "ket_knowledge", "name": "knowledge_search", "libraries": ["docs"]}]` |
| Gemini | `tools: [{"ketKnowledge": {"libraries": ["docs"]}}]` |

- Shorthand `ket_knowledge: true | {…}` at top level (passes through SDKs as `extra_body`); presets, alias `tools` config and the `ai.enable_tools` effect set it too. `true` means every library the caller may read.
- The model sees a function tool `knowledge_search {query}` (rename with `name`), with an optional `knowledge_fetch {id}` when `fetch: true`. Results are formatted like 16 §5.5 (Anthropic `search_result` blocks, numbered text otherwise, ≤ 32 KB per call); citations in the final answer are normalized to the client's shape as the `web` plugin does (04 §25.2), with `ket://knowledge/…` URLs replaced by the document `uri` when it has one.
- Limits join the loop's: `max_uses` [3, cap 20] counts against `max_tool_calls`; each search is a `$ai_tool_call` row (`ai_tool_calls`, #310) with `tool = "ket_knowledge"`.
- A request may carry `ket_search` and `ket_knowledge` together; tool names must not collide (`400 invalid_input`, `details.reason = "tool_name_conflict"`).

### 8.3 Scripts

`utils.knowledge.search`, `.answer`, `.fetch`, `.upsert`, `.remove` (§21.1), capability `knowledge: "read" | "write"` (included in `capabilities("all")`, R-26). Library scope for scripts is the env's libraries; a script cannot read another env's.

### 8.4 Ket's agent and the support agent

- Ket's agent (07 §5) gains `knowledge_search` and `knowledge_fetch` in its core toolset when the env has at least one library; the project brief lists libraries (name, sources, size, freshness). Answers cite `[n]` with entity cards linking the chunk in the library browser. `docs_search` over Ket's own docs (07 A11) stays separate.
- The support agent (§14) and the help center "Ask AI" (§15) call `knowledge.answer` on their configured libraries.

### 8.5 Access scopes

- Keys: `pat`, `sat` and `sk` rows gain the restriction `knowledge_libraries` (list of `kbl_` ids or slugs; empty = all the key's envs allow); `vk` virtual keys gain the same list for `ket_knowledge`; OAuth grants (`ket_mcp_`) store the libraries the member picked on the consent screen.
- Aliases: alias config `knowledge: {libraries: [...], allow_request_override: false}` limits what `ket_knowledge` may search for requests through that alias.
- Effective libraries = requested ∩ key ∩ alias ∩ the actor's `knowledge:read` envs. Members with `knowledge:read` see every library of their envs.

## 9. Usage, unanswered questions and playground

### 9.1 Retrieval log

Analytics table `knowledge_queries` (one row per search): `env_id`, `ts`, `query_id` (`kbq_`), `library_ids`, `actor_kind` (`support_agent`, `help_center`, `ket_knowledge`, `mcp`, `script`, `agent`, `playground`, `api`), `key_id`, `member_id`, `user_id` (end user when known), `ai_request_id`, `ticket_id`, `query` (masked by the env PII policy), `hits`, `top_score`, `chunk_ids`, `answered` (for answers), `feedback` (−1/0/1 from the help center, widget or support member), `latency_ms`, `rerank_used`. DSR subject `user_id`. Retention follows the env's AI log retention.

### 9.2 Usage

`knowledge.usage {library?, since, group_by}`: queries per day by actor kind, key and library; hit rate (queries with ≥ 1 hit above `min_score`); answer rate; top retrieved documents and chunks; documents never retrieved in the window; latency p50/p95; embedding tokens and cost by source; freshness per source.

### 9.3 Unanswered questions

Questions with no hit, `answered = false`, a support handoff after an AI answer, or negative feedback. `knowledge.unanswered` lists them grouped into topics by the clusters engine (`Ket.Clusters` space `knowledge_gaps`, §17), with counts, examples and trend. Actions: "Draft article" (the help center editor opens a draft the AI writes from the cluster's examples and, when present, the member replies that resolved the matching tickets), "Add text source", "Dismiss".

### 9.4 Playground

`knowledge.playground {libraries, query, settings_override?}` runs search and answer with optional unsaved settings (mode, weights, top_k, reranker, min score, prompt) and returns every stage: BM25 hits with scores, vector hits with distances, fused ranks, rerank scores, the final passages, the prompt sent and the answer with citations. "Save settings" writes the override to the library.

# Part B — Support

## 10. One inbox (`Ket.Support`)

### 10.1 Tickets

`tickets` (`tkt_`), env-scoped:

| Field | Notes |
|---|---|
| `number` | per-env sequence shown as `#1234` |
| `type` | project registry `ticket_type` (01 §4.8): built-ins `feedback`, `question`, `bug`, `request`, `incident`; custom types with icon and default fields |
| `subject` | from the first message, the email subject or AI (editable) |
| `status` | `new`, `open`, `pending` (waiting on the requester), `on_hold` (waiting on a third party), `solved`, `closed` (solved + 7 days, setting), `spam` |
| `priority` | 1..5, 5 = most urgent (OD-06) |
| `channel_id`, `source` | `spc_` and `widget`, `email`, `slack`, `msteams`, `discord`, `telegram`, `whatsapp`, `api`, `feedback`, `survey`, `crash_dialog`, `help_center`, `script` |
| requester | `user_id` / `app_user_id` / `anonymous_id` (identified end user, `identity_verified`), or `contact_id` (`ctc_`) |
| `assignee_member_id`, `team_id` | one responsible member (DESIGN.md "one owner"); team `tea_` |
| `tags`, `custom_fields` | JSON; field definitions per project (`support_fields`) with types text, number, date, select, multi-select, user, URL |
| `sla_policy_id`, timers | `first_response_due_at`, `next_response_due_at`, `resolution_due_at`, `first_responded_at`, `solved_at`, `breached` flags, `paused_ms` |
| AI | `ai_state` (`none`, `handling`, `handed_off`, `resolved`), `ai_summary`, `ai_category`, `ai_sentiment_*`, `ai_urgency`, `language`, `cluster_id` (`fcl_`) |
| links | `feedback_id`, `issue_id` (`iss_`), `crash_id`, `ai_conversation_id`, `merged_into`, `parent_ticket_id` |
| `csat_rating`, `csat_comment` | §16.2 |
| `external_refs` | email thread ids, Slack channel + `thread_ts`, Teams conversation id, Discord thread id, Telegram chat + message, WhatsApp wa_id |
| `snoozed_until`, `last_message_at`, `last_requester_message_at`, `inserted_at`, `updated_at`, `deleted_at` | |

### 10.2 Feedback becomes a ticket type

- Every new feedback row (any source except `estimated` and test responses) creates a ticket of type `feedback` with `feedback_id` set and the feedback message as the first ticket message. Survey responses create tickets only when they carry open text or a detractor score (env setting `support.tickets_from_surveys`: `all` \| `text_or_detractor` [default] \| `none`).
- The workflow fields move to the ticket: `feedback.status`, `assignee_member_id`, `priority` and `tags` become read-through views of the linked ticket. Migration: one ticket per existing feedback row (status map `new → new`, `triaged → open`, `in_progress → open`, `closed → solved`, `spam → spam`; assignee, priority, tags copied); `feedback.ticket_id` is added and filled. `feedback.update` keeps its input and writes the ticket.
- `Ket.Feedback.Inbox` delegates to `Ket.Support.Inbox`. AI triage (`Ket.AI.FeedbackTriage`) keeps writing the feedback row and mirrors `ai_*` fields to the ticket; it also triages non-feedback tickets (`ticket_triage` purpose, same daily cap setting). Feedback clusters (`fcl_`) keep their ids and cover tickets of every type (space `support` of `Ket.Clusters`, §17.1).
- Surveys, NPS and survey results are unchanged (06 §3.5).

### 10.3 Contacts

Requesters that are not (yet) identified users: `support_contacts` (`ctc_`): `email` (vault-encrypted) with `email_hash` (HMAC for lookup), `name`, `handles` (Slack user id + team, Teams AAD id, Discord user id, Telegram user id, WhatsApp number hash), `org_name` (Slack Connect org, email domain), `user_id` once linked. Linking: an identified user with the same verified email (`$email` property with `identity_verified`) links automatically; members can link by hand. A contact's tickets show on the user page after linking.

## 11. Conversations

- **Messages** (`ticket_messages`, `tkm_`): `kind` (`message` from the requester, `reply` public, `note` internal, `event` system: status, assignment, SLA, merge, AI handoff), `author` (`member`, `requester`, `ai_agent`, `script`, `integration`, `system`), `body_md`, `body_html` (email), `body_text`, attachments (object storage `support-media`, refs in `attachments`), `channel_delivery` (`queued`, `sent`, `delivered`, `read`, `failed` with error), `external_id`, `cited_chunk_ids`, `ai_request_id`, `edited_at`. Notes support `@member` mentions (notification) and are never sent to a channel or the AI agent's requester-facing output.
- **Composer:** markdown with a channel-aware preview (email HTML, Slack mrkdwn, Teams, Discord, Telegram HTML, WhatsApp text), attachments, canned reply picker (`/` or `#`), "Draft with AI" (§14.3), send-and-set-status (Send, Send and mark pending, Send and solve).
- **Canned replies and macros** (`canned_replies`, `cnr_`): name, shortcut, folder, body with Liquid variables (`{{ ticket.number }}`, `{{ requester.first_name }}`, `{{ member.name }}`, custom fields, user properties), scope (personal, team, env), and optional actions (status, priority, tags, type, assign, custom fields) run on use; usage counts.
- **Tags and fields:** env tag list with colors; fields from `support_fields`.
- **Merge, split, link:** merge tickets of the same requester (messages move, the source closes with `merged_into`); split a message into a new ticket; link to a crash issue, a feedback cluster, another ticket (parent/child) or an external URL.
- **Collision:** Phoenix Presence on `support:ticket:<id>` shows who is viewing and typing; sending while another member typed a reply in the last 30 s asks to confirm.
- **Snooze:** until a time or until the requester replies; snoozed tickets leave the default views.
- **Views:** saved views on the R-33 custom views (#283) with built-ins: My open, Unassigned, Breaching soon, Pending, AI handling, All; filters on every field, KEX for advanced filters; sort by SLA due, priority, last message.
- **Bulk actions:** status, assign, tags, priority, merge, macro, spam (#330).

## 12. Intake channels

A **support channel** (`support_channels`, `spc_`) is one intake: `kind`, `name`, config, `integration_id` (`int_`) for vendor-backed kinds, default type, team, SLA policy, AI agent mode (§14.1), auto-acknowledge (canned reply), business hours. Every channel turns inbound messages into ticket messages through `Ket.Support.Intake.receive/2` (dedupe by `external_id`, thread to a ticket, run **support.messageReceived** hooks, route, SLA, AI agent) and sends public replies through `Ket.Support.Outbound.deliver/2` (Oban queue `support_out`, retries with backoff, delivery status back on the message).

### 12.1 Web widget chat (`widget`)

- The feedback widget (`@ket/ui/feedback`, #90) gains a **Messages** tab and a chat view (lazy chunk `@ket/ui/support`, ≤ 22 KB gz, loaded on open; a harness line in `scripts/ci/sdk-size.mjs`); `@ket/js` adds `ket.support.open()`, `.close()`, `.send({message, attachments?})`, `.conversations()`, `.on("message" | "unread", fn)`, `.unreadCount()`; `@ket/react` adds `<SupportButton/>` and `useSupport()`. R-38 custom widget UIs (#377) get the support actions in their contract.
- Edge endpoints (public key, surface `sdk`; the Ket user token makes the identity verified, 01 §4.7): `POST /i/v1/support/messages`, `GET /i/v1/support/conversations`, `GET /i/v1/support/conversations/:id`, `POST /i/v1/support/conversations/:id/read`, `POST /i/v1/support/csat`, and live updates `GET /i/v1/support/stream` (SSE, the transport of computed values, OD-43/#29; ETag polling fallback). Anonymous users get a conversation token (signed, per env, stored by the SDK) so they can continue; without a token or verified identity, nobody can read another conversation.
- **Context attached** (shown in the ticket sidebar, with the consent the SDK holds): the identified user (verified flag) and their user page link; the last 50 events of the session (or 30 minutes); the session's replay (M, R-43: opening the messenger fires a replay trigger with the pre-buffer when the env records replays; the ticket links the recording); errors (crash occurrences of the session and the last 24 h); page URL, device, release, evaluated flags. Each part is a setting (`support.widget.context`), all on by default. The AI agent sees only the parts allowed by `support.ai.context` [user, page, errors].
- Features: typing indicator, read receipts, attachments (images and files ≤ 10 MiB), article suggestions while typing (help center search), "Talk to a human" button, email capture when no member is online (replies then also go by email through the env's email channel), CSAT prompt after `solved`, offline/business-hours notice, i18n en/de/fr/es/it.
- Android: `Ket.support` SDK APIs in `packages/sdk-kotlin` and the messenger UI through the R-38 webview host (`KetUiHost`, #381). Other native SDKs get the API when their SDK lands.

### 12.2 Email (`email`)

- **Address:** each email channel has a support address (e.g. `support@example.com`) forwarded or delivered to Ket through one of the inbound kinds, plus a reply-token address form `<local>+t_<token>@<domain>` used as `Reply-To`.
- **Inbound kinds** (integration capability `email_inbound`, §12.4):
  - `imap`: polling every 60 s (IDLE when the server supports it **[verify]**), folder, mark seen or move to a processed folder, password or OAuth2 XOAUTH2 (Gmail, Microsoft 365) **[verify scopes]**, TLS required.
  - `postmark_inbound`: inbound webhook JSON (`From`, `To`, `Subject`, `TextBody`, `HtmlBody`, `StrippedTextReply`, `Headers`, `Attachments` base64), Basic auth on the webhook URL **[verify]**.
  - `ses_inbound`: SNS notification (signature verified against the SNS signing cert) with the raw MIME inline or in S3 (S3 action, fetched with the install's credentials) **[verify]**.
  - `mailgun_inbound`: routes `forward()` multipart POST with `timestamp`/`token`/`signature` HMAC-SHA256 over the webhook signing key, `body-mime` or parsed fields **[verify]**.
  - `sendgrid_inbound` (Inbound Parse, raw MIME option) and `raw_mime` (a generic signed webhook carrying RFC 5322 bytes) **[added]**.
- **Parsing:** MIME via `mail` (Hex, already used by Swoosh) **[verify it parses multipart/alternative and attachments as needed; else `gen_smtp`'s `mimemail`]**; text preferred, HTML sanitized; quoted replies stripped (`StrippedTextReply` when given, else Ket's quote heuristics for Gmail, Outlook, Apple Mail and "On … wrote:" patterns in the five widget languages); signatures folded.
- **Threading:** reply token in the recipient address, then `In-Reply-To`/`References` against stored `Message-ID`s, then a `[#1234]` subject tag; otherwise a new ticket. CC recipients become ticket participants (replies keep them in CC).
- **Loops and noise:** `Auto-Submitted`, `Precedence: bulk|auto_reply`, `X-Autoreply`, mailer-daemon senders and bounce formats never create tickets or auto-acks; ≤ 20 tickets per sender per hour; spam score header thresholds per kind.
- **Replies:** through the G email providers (#116 and plan/g's provider installs and script providers): `From` the channel address, `Message-ID` generated and stored, `In-Reply-To`/`References` set, HTML from the support email template (a React email of R-38 when one is bound), plain-text part, attachments. Bounces from the provider's webhooks mark the message `failed`.

### 12.3 Chat apps (through `Ket.Integrations`, #230)

New integration capability `support_channel` (two-way: inbound events plus threaded replies). The outgoing-only notification kinds of 12 §4.3 stay as they are; the two-way kinds below are new:

| Kind | Inbound | Replies | Notes |
|---|---|---|---|
| `slack_app` | Events API (`message`, `app_mention`) with signing-secret verification (`X-Slack-Signature` v0 HMAC), or Socket Mode for installs without a public URL **[verify]** | `chat.postMessage` with `thread_ts`; files via the external upload flow **[verify]** | Ket generates the app manifest (scopes, events, redirect). **Slack Connect:** each shared channel maps to a customer org (contact `org_name`); a top-level message opens a ticket, its thread is the conversation. Optional **member mirror**: an internal channel gets one thread per ticket; replies there from linked members (Slack user ↔ member email) are sent to the requester, `!note` posts an internal note |
| `msteams_bot` | Bot Framework activities on `/integrations/msteams_bot/<int>/messages`, JWT validated against the Bot Connector OpenID metadata **[verify]** | Bot Connector `replyToActivity` in the conversation **[verify]** | Ket generates the Teams app package (manifest + icons); channel and 1:1 chats |
| `discord_bot` | Gateway WebSocket (one connection per install on the `jobs` role, leader via `Ket.Shard`), `MESSAGE_CREATE` with the Message Content privileged intent **[verify]** | REST `POST /channels/{id}/messages`; one thread per ticket (or a forum post in a forum channel) | channel picker: support channel or forum |
| `telegram_bot` | `setWebhook` with `secret_token`, checked from `X-Telegram-Bot-Api-Secret-Token` | `sendMessage` with `reply_parameters`; topics in forum supergroups via `message_thread_id` | private chats and groups |
| `whatsapp_cloud` | Meta Cloud API webhooks, `X-Hub-Signature-256` with the app secret, verify-token handshake | `/{phone-number-id}/messages`; outside the 24 h customer-service window only approved templates **[verify current window and pricing rules]** | the composer shows the window state and offers templates outside it |

Every kind maps its user handle to a contact (§10.3), downloads attachments into `support-media` (≤ 25 MiB), honours `429`/`Retry-After`, and has a fake server in tests (§28).

### 12.4 Integration capabilities and kinds (extends 12 §2.3)

| Capability | Kinds |
|---|---|
| `email_inbound` | `imap`, `postmark_inbound`, `ses_inbound`, `mailgun_inbound`, `sendgrid_inbound`, `raw_mime` |
| `support_channel` | `slack_app`, `msteams_bot`, `discord_bot`, `telegram_bot`, `whatsapp_cloud` |
| `mcp_source` | `mcp_proxy` (§18.2) |

### 12.5 API and other sources

`tickets.create` (REST, scripts, MCP, the agent) opens a ticket for any requester; the help center contact form (§15) and the crash report dialog create tickets; scripts can reply through `utils.support.reply` (§21.1).

## 13. SLAs, business hours, routing and escalation

### 13.1 Business hours (`business_hours`, `bhr_`)

Time zone, weekly intervals per weekday, holidays (dates or ranges, optional iCal URL refreshed daily), name. Channels and SLA policies reference one; the env default is 24/7.

### 13.2 SLA policies (`sla_policies`, `sla_`)

- Ordered policies; the first whose `when` (KEX over the ticket: priority, type, channel, tags, custom fields, requester properties and cohorts) matches applies at creation and on changes of those fields.
- Targets per priority: first response, next response (after each requester message), resolution; in business hours or calendar time; `pending` and `on_hold` pause the resolution timer (setting).
- Timers live on the ticket; `Ket.Support.SLA` computes due times with the business-hours calendar, and a per-minute job (`support_sla`, jobs role) marks warnings (at 75 %, setting) and breaches.
- Breach and warning write `event` messages, `$ticket_sla_warning` / `$ticket_sla_breached` events, and fire **support.slaBreached**.

### 13.3 Routing (`support_routing_rules`, `srr_`)

- Ordered rules with `when` (KEX as above plus message text matchers: contains, regex, language, AI category) and actions: set team, assign member, assign by method, set type, priority, tags, fields, SLA policy, AI agent mode, apply a canned reply, mark spam; `stop` [on].
- Methods: `round_robin` (per-team cursor), `least_open` (fewest open tickets), `manual` (stay unassigned in the team view). Members have a support profile per project (`support_member_profiles`): availability (`available`, `away`, `offline`, auto-away after 15 min idle in the dashboard), `max_open` (load cap), skills (tags matched by rules). Unavailable or full members are skipped; nobody available → the team queue.
- **support.route** provider hooks run after the rules and may return `{assignee?, team?, priority?, tags?}`.
- Reassignment on handoff, on member deactivation and on breach (rule action).

### 13.4 Escalation alerts

- New alert metrics in the #232 catalog: `support.sla_breaches`, `support.sla_warnings`, `support.unassigned_age_p90`, `support.backlog`, `support.first_response_p90`, `support.ai_handoff_rate`, `support.csat_avg`, per env with filters (team, channel, type, priority). Rules, routing, cooldown, quiet hours and channels are the existing ones (12 §4).
- A breach can also open an incident (`inc_`) linked to the ticket and page a channel directly (SLA policy action `alert: {channel_ids, after_breach_minutes}`).

## 14. AI support agent (`Ket.Support.Agent`)

### 14.1 Modes

Per channel, overridable by routing rules: `off`, `draft` (the AI writes a draft reply for the assigned member; nothing is sent), `autopilot` (the AI answers first and keeps answering until handoff), `autopilot_off_hours` (autopilot outside the channel's business hours, draft inside). Default `draft` for new channels once the env has a library; `off` otherwise.

### 14.2 Answer-first loop

On a requester message in a ticket with `ai_state` `none` or `handling`:

1. Build the context: the ticket thread (requester messages and public replies only), the allowed context parts (§12.1), the persona prompt (managed prompt `support_agent`, editable), the ticket's language.
2. `knowledge.answer` over the channel's libraries (default all env libraries plus the help center) with tools: `knowledge_search`, `knowledge_fetch`, and the Ket tool handlers the channel allows (`ai.tool(...)` handlers, 16 §6, e.g. an order lookup), through the J tool loop. Structured output: `{action: "reply" | "handoff" | "ask_clarification", reply_md?, citations, handoff_reason?, confidence}`.
3. **Handoff** when: the model chooses it; no passage above `min_score`; the requester asks for a human (button or detected intent); negative sentiment below a threshold; more than `max_ai_turns` [4] AI replies; a handoff rule (KEX) matches; a guardrail blocks; the AI budget is exhausted. Handoff sets `ai_state = handed_off`, status `open`, routes (§13.3), writes a handoff note with the AI summary, and tells the requester (canned text per locale).
4. **Reply** posts through the channel with citations rendered per channel (links to help center articles or document URIs), sets `ai_state = handling`, status `pending`. **support.agentReply** manipulator hooks may rewrite or block the reply before it is sent.
5. A requester's confirmation ("that solved it", the widget's "Resolved" button) or no reply within `auto_solve_after` [48 h] solves the ticket with `ai_state = resolved`.

End-user text is untrusted: the 04 guardrails (prompt injection, moderation, #167) run on input; tool handlers see only the ticket's requester; the agent cannot change ticket fields other than status, tags (from an allowed list) and handoff.

### 14.3 Drafts for members

"Draft with AI" in the composer (and auto-drafts in `draft` mode) uses the same loop with `action` forced to `reply`, the member's partial text as a hint, and the internal notes included; drafts are `ai_draft` messages visible only to members until sent. "Improve", "Shorten", "Translate to requester's language" and "Summarize ticket" are quick actions.

### 14.4 Cost and metrics

Calls go through the proxy with `feature = "support_agent"` and an env daily budget (`support.ai.daily_budget_micros`). Metrics: AI resolution rate (solved with `ai_state = resolved` and not reopened within 7 days), handoff rate and reasons, AI vs human CSAT, first response time, cost per resolution, citations used.

## 15. Help center

- **Help centers** (`help_centers`, `hlp_`), one or more per env: name, slug, locales (default and enabled), theme (logo, the three-input OKLCH theme of DESIGN.md: accent, background, contrast; light/dark), custom domain (served by Host header; TLS stays with the self-hoster's proxy), access (`public` [default], `signed_in` (a Ket user token, 01 §4.7), `members` (internal knowledge base)), contact form on/off (creates tickets on a chosen channel), "Ask AI" on/off (libraries), header links, footer, analytics (`$help_*` events with the env's public key, consent as the snippet).
- **Collections** (`help_collections`, `hcc_`): nested one level, ordered, icon, per-locale names.
- **Articles** (`help_articles`, `hca_`): markdown with callouts, images (uploaded to `support-media`), embeds (video URL, code), per-locale translations (AI translation as a draft per locale), versions (`help_article_versions`: draft, published, scheduled), slug, SEO title and description, related articles, author, `updated_at` shown. **Git mode** [added]: a help center may sync articles from `help/<collection>/<slug>.<locale>.md` in the project repo (front matter: title, collection, order, tags), interpreted on ref updates like R-38 items; dashboard edits then commit to the repo.
- **Site** (server-rendered HTML, no client framework, `/help/<hlp_slug>/…` and the custom domain): home with collections and search, collection pages, article pages with "Was this helpful?", table of contents, breadcrumbs, locale switcher, `sitemap.xml`, `robots.txt`, Open Graph tags, `hreflang`; search via `knowledge.search` on the help center library (BM25 + vector) with keyboard navigation; "Ask AI" via `knowledge.answer` with citations to articles and a "Contact support" fallback that opens the contact form or the widget.
- **Metrics:** views, searches, failed searches (feed §9.3), helpful ratio, deflection (searches or answers without a ticket in the next 24 h), top articles; article feedback rows go to the library's `knowledge_queries.feedback` when tied to an answer.

## 16. Support reporting and CSAT

### 16.1 Events and dashboards

- Every ticket lifecycle change emits an event through the server-ingest path (requester as the user when known, else the contact as a distinct id `contact:<ctc>`): `$ticket_created`, `$ticket_message` (`author_kind`, `channel`), `$ticket_assigned`, `$ticket_status_changed`, `$ticket_solved` (durations), `$ticket_reopened`, `$ticket_sla_warning`, `$ticket_sla_breached`, `$ticket_ai_handoff`, `$ticket_csat`, `$help_article_viewed`, `$help_search`, `$help_answer`. Properties carry ticket number, type, channel, team, assignee, priority, tags, AI state.
- A shipped dashboard template "Support" (21 §7 template mechanism): volume by channel and type, backlog, first response and resolution time (p50/p90, business hours), SLA attainment, assignee performance, CSAT, AI resolution and handoff rates, help center deflection; all tiles are ordinary insights.
- `support.stats {since, group_by}` answers the same numbers as one Op for scripts, MCP and the agent.

### 16.2 CSAT

After `solved`, a CSAT request goes through the ticket's channel (widget prompt, email link to a Ket-hosted one-question page, a chat-app message with buttons where the platform supports them **[verify per kind]**); the answer is stored on the ticket and as a `csat` survey response (06 §3.5) of the env's built-in "Support CSAT" survey, so survey results, NPS-style reports and feedback triage treat it like other responses. Attributed to the solving member or the AI agent.

# Part C — AI clusters

## 17. AI clusters (`Ket.AI.Clusters` on `Ket.Clusters`)

### 17.1 One clustering engine

`Ket.Feedback.Clusters` is generalized into `Ket.Clusters` with a `space` parameter (`feedback`, `support`, `ai`, `mcp_intent`, `knowledge_gaps`): online assignment to the nearest centroid with a threshold, centroids as running means in the app DB, the nightly recluster (merge above a centroid similarity, regenerate titles of clusters that changed by > 20 %, never a member-edited title), and AI naming. Feedback keeps its table and ids (`feedback_clusters`, `fcl_`) as the storage of spaces `feedback` and `support`; the other spaces use `ai_clusters` (`aic_`). The behaviour of #91 stays byte-for-byte (its tests are the regression suite).

### 17.2 Settings (per env, opt-in)

`settings.ai.clusters` (Op `ai_cluster_settings.update`): `enabled` [off], `method` `embeddings` \| `llm`, `items` (`generations`: one AI request; `traces`: a conversation or a request chain grouped by `ai_conversation_id`/trace id) [generations], `text` (`last_user_message` [default], `first_user_message`, `conversation_summary`, `system_and_user` (system prompt hash excluded from text, shown as a facet)), `sample_pct` [10 for production, 100 elsewhere], `filters` (KEX over the request: alias, model, feature, key, metadata), `embedding_alias`, `naming_alias`, `classification_alias`, `threshold` [0.80], `daily_cap` [5 000 items], `pii` `env_policy` [default] \| `strict` (all PII detectors redact) — masking always runs before any text leaves for embedding or classification (`Ket.Compliance.PII.scrub(text, :ai_outbound)`), and requests whose log level stores no content (04 OD-55 metadata mode) are skipped with a counter.

### 17.3 Methods

- **Embeddings + clustering.** Sampled items are masked, embedded through the admin-chosen alias, assigned online (threshold), and reclustered nightly: centroids recomputed from stored embeddings, small clusters (< 5 items in 14 days) folded into "Other", merges above 0.9, and a weekly full pass over a sample (≤ 50 000 items) with agglomerative clustering at the threshold to find structure the online pass missed. Topic names and one-line descriptions come from `naming_alias` over up to 20 representative items per cluster.
- **LLM classification.** Topics are admin-defined (`ai_clusters` with `origin = defined`: name, description, examples) or auto-proposed. Items are classified in batches of 20 per call into one topic key or `other` (JSON). Weekly, the model reads a sample of `other` items and proposes new topics (`origin = proposed`, `status = proposed`) that an admin accepts (becomes `defined`), edits or rejects; accepted topics classify from then on, and "Backfill" reclassifies the last N days within the cap.
- Switching method keeps the old assignments (each row records its `method` and `run_id`); views filter by the current method.

### 17.4 Storage

- App DB `ai_clusters` (`aic_`): `env_id`, `space`, `method`, `origin` (`discovered`, `defined`, `proposed`), `status` (`active`, `proposed`, `rejected`, `merged`, `archived`), `title`, `description`, `examples`, `centroid` (embedding method), `size`, `title_edited`, `merged_into`. `ai_cluster_runs` (`acr_`): nightly, weekly and backfill runs with counts, cost and errors.
- Analytics `ai_cluster_items` (three backends): `env_id`, `ts`, `space`, `item_id` (AI request, conversation, MCP call or ticket id), `cluster_id`, `score`, `method`, `run_id`, `embedding` (embedding method only), `user_id`, `version`. DSR subject `user_id`; ch-row-policy headers.

### 17.5 Metrics and drill-down

- `ai_clusters.metrics {cluster_ids?, since, interval}` per cluster and per day: items, users, cost (sum of request cost), latency p50/p95, error rate, tokens, eval scores (online evals #168, mean per evaluator), feedback (explicit `feedback` rows linked by `ai_request_id`, satisfaction estimates, thumbs), share of traffic, and the trend versus the previous period. Joins run in the analytics backend over `ai_cluster_items`, `ai_requests` and the eval rows.
- Drill-down: sample traces and generations (`ai_clusters.samples`, stratified by recency, errors and cost), conversations, top users (link to the user page), top aliases/models/keys, the cluster's emerging and fading terms.
- The request log (`ai_requests.list`) gains the filter `cluster_id` (and `cluster:<aic_…>` in its search syntax); the trace detail shows the cluster chip.
- `insights` gain the breakdown `$ai_cluster` for `$ai_request` events, so any trend can split by topic.

# Part D — MCP analytics

## 18. Capture

A **monitored MCP server** (`mcp_servers`, `mcs_`) is one customer MCP server in an env: name, slug, `capture` modes (any of `sdk`, `proxy`, `otel`, `hosted`), upstream URL (proxy), identity rules (§19.3), intent settings (§20.2), PII policy for arguments (`args: shapes_only` [default] \| `masked` \| `full`). Every capture path writes the same events and `mcp_calls` rows (§19).

### 18.1 SDK middleware

Packages that wrap the official MCP SDKs' server side and emit `$mcp_*` events through the matching Ket server SDK (or the HTTP ingest API when none is installed):

| Language | Package | Wraps |
|---|---|---|
| TypeScript | `@ket/mcp` | `@modelcontextprotocol/sdk` `McpServer` / `Server` (request handlers and transports) |
| Python | `ket-mcp` | `mcp` (FastMCP and the low-level server) |
| Go | `github.com/<org>/ket-go/mcp` | the official Go SDK `modelcontextprotocol/go-sdk` **[verify module path]** |
| C# | `Ket.Mcp` | `ModelContextProtocol` NuGet (server filters) **[verify hook points]** |
| Java, Kotlin | `dev.ket:ket-mcp` | the official Java SDK and the Kotlin SDK **[verify]** |
| Ruby, Rust, Swift, PHP | `ket-mcp` per ecosystem | the official SDKs where they exist on 2026-12-04 **[verify which are official and maintained]** |

- One call to install (`instrumentMcp(server, {ket, serverId, identify, intent})` and equivalents); it records `initialize` (client name and version, protocol revision, capabilities), `tools/list`, every `tools/call` (tool, latency, `isError`, JSON-RPC error code, argument shape, result size), `resources/read`, `prompts/get`, sampling and elicitation requests, and session lifecycle.
- `identify(ctx)` returns the end user (`app_user_id`, optional email or properties) from the request's auth info; `intent` (§20.2) adds an optional argument to each tool's input schema (`ket_intent`, description "Why are you calling this tool, in one sentence") that the middleware strips before the handler runs; off by default.
- Batching, retries and a bounded queue come from the host Ket SDK; the middleware never fails a call (errors are logged). Per-language toolchains stay opt-in (owner rule).

### 18.2 Ket MCP proxy (`mcp_proxy` kind)

- `POST|GET|DELETE /mcp-proxy/v1/<env_slug>/<mcs_slug>` (and Host-based routing for a custom domain such as `mcp.example.com`) forwards Streamable HTTP to the upstream URL, streaming SSE responses as they arrive; the legacy HTTP+SSE transport (`GET /sse` + `POST /messages`) is also proxied **[verify which clients still need it]**.
- Auth passthrough: `Authorization` and other configured headers are forwarded; `401` with `WWW-Authenticate` is returned as is; the upstream's protected-resource metadata (RFC 9728) is fetched and served with `resource` rewritten to the proxy URL, so OAuth clients bind tokens to the URL they call **[verify client behaviour with a rewritten resource and the upstream AS's audience checks; option `rewrite_resource: false` passes it unchanged]**.
- The proxy parses JSON-RPC messages in both directions (batches too), records timings per request id, and never alters payloads. Limits §26; upstream timeouts answer a JSON-RPC error and record `status = timeout`.
- Runs on the edge role through `Ket.Egress` (SSRF rules apply; the upstream allowlist is the install's URL).

### 18.3 OTel spans

The OTLP receiver (#235) maps MCP spans in `otel_spans` to `mcp_calls` rows (`source = otel`) at ingest when the env enables `mcp.otel_capture`: spans with MCP semantic-convention attributes (`mcp.method.name`, `mcp.session.id`, `gen_ai.tool.name`, `gen_ai.operation.name = execute_tool`, `jsonrpc.request.id`, `error.type`) **[verify the attribute names and stability in the current OTel GenAI/MCP semantic conventions]**. `service.name` maps to a monitored server by a rule (exact or glob), creating one on first sight when `auto_create` is on. Client name comes from span attributes when present, else from the parent span's resource.

### 18.4 Ket-hosted MCP servers

Scripts define MCP servers that Ket serves (§21.1): `mcp.server(name, {title, version, auth})` with `.tool(name, def, handler)`, `.resource(uriTemplate, def, handler)`, `.prompt(name, def, handler)`. Ket serves them at `/mcp-hosted/v1/<env_slug>/<name>` on the `Ket.MCP` transport (07 §4.3) with the protocol revisions of 07 A2. Auth modes: `none`, `bearer` (static tokens in the vault), `jwt` (JWKS URL, audience, claims → user), `ket_user_token` (01 §4.7), `script` (**mcp.authenticate(server)** provider hook). Every call is captured with `source = hosted` and runs as a script invocation (logs, spans, budgets, R-36 roles). Tool results and errors follow MCP shapes; elicitation is not offered to script tools in v1 (the handler returns an error instead).

## 19. Event model

### 19.1 Events and table

- Events (`events` table, so funnels, paths, cohorts and insights work unchanged): `$mcp_initialize`, `$mcp_session_started`, `$mcp_tools_listed`, `$mcp_tool_call`, `$mcp_resource_read`, `$mcp_prompt_get`, `$mcp_session_ended` (derived), with properties `$mcp_server` (`mcs_`), `$mcp_client`, `$mcp_client_version`, `$mcp_protocol`, `$mcp_session_id`, `tool`, `status` (`ok`, `tool_error`, `protocol_error`, `timeout`, `auth_error`), `error_code`, `latency_ms`, `args_shape`, `intent`, `$mcp_source`.
- `mcp_calls` (three backends, the fast path for the tool views): `env_id`, `ts`, `server_id`, `call_id`, `session_id`, `method`, `tool`, `client_name`, `client_version`, `protocol`, `status`, `error_code`, `error_message` (masked, ≤ 512 bytes), `latency_ms`, `request_bytes`, `response_bytes`, `args_shape_hash`, `args_shape` (JSON type skeleton: keys with types and array lengths bucketed, no values), `args` (only with `args: masked|full`), `intent`, `intent_source` (`explicit`, `inferred`), `intent_cluster_id`, `user_id`, `app_user_id`, `distinct_id`, `trace_id`, `ai_request_id` (when the call came from a Ket-proxied model's tool loop), `source`. Sort key `(env_id, server_id, ts, call_id)`; DSR subject `user_id, app_user_id`; ch-row-policy headers; retention follows the env event retention.
- `mcp_tools` (app DB): the tool catalog per server seen in `tools/list` (name, description, input schema hash and schema, first and last seen, annotations), so the views show undocumented changes ("schema changed on …").

### 19.2 Clients and sessions

- **Client registry** `priv/mcp/clients.json`: known `clientInfo.name` values and user-agent patterns mapped to a display name and logo (Claude desktop and web, Claude Code, ChatGPT, Cursor, VS Code Copilot, Windsurf, Zed, Gemini CLI, Codex, Goose, Cline, Continue, LibreChat, n8n, …) **[verify the names each client sends]**; unknown names show as sent.
- **Sessions:** the `Mcp-Session-Id` header when the transport has one; for the stateless 2026-07-28 revision (no `initialize` handshake, 07 A2), an explicit session or conversation id in `_meta` when the client sends one **[verify the field]**, else a derived session: same server, client, user (or token hash) and a gap below 30 minutes. `$mcp_session_ended` is derived after the gap.

### 19.3 Identity

Per server, ordered identity rules map a call to an end user: JWT claim (`sub`, `email`, custom path) with signature verified against a JWKS URL or decoded unverified (marked unverified), a header, an OAuth token introspection URL (cached 5 min), or the **mcp.identify(server)** provider hook. SDK middleware uses `identify`. Resolved users get `user_id` (02 §8.1) and appear on the user page's MCP tab.

## 20. Views (`mcp.*` Ops, dashboard §27)

### 20.1 Tools and failures

Per server and window: calls, users, sessions, error rate, latency p50/p95/p99 per tool; status breakdown; top error codes and messages; **failing argument shapes** (shapes ranked by failure rate with their share of calls and an example masked payload when stored); per-client breakdown (each tool's success and latency by client and client version); tools never called; tools whose schema changed; a trend per tool.

### 20.2 Intent

Intent per call: the explicit `ket_intent` argument (§18.1) or a client-sent `_meta` intent, else inferred when `intent.infer` is on (a chat alias reads the tool name, argument shape and the previous calls of the session, sampled at `intent.sample_pct` [10], masked like §17.2). Intents are clustered with the clusters engine (space `mcp_intent`, embeddings or LLM classification per the env's AI clusters method), giving intent topics with calls, success rate and tools used; "Tools agents use for this intent" and "Intents with no successful tool".

### 20.3 Agent sessions, funnels and paths

- Sessions list (client, user, calls, tools, errors, duration, outcome = last call status), session detail as a timeline of calls with arguments shapes, results sizes and errors, linked trace and AI request.
- Funnels and paths over tools reuse the insight engine (#30, #32) on `$mcp_tool_call` with a "tool step" shorthand (`tool = search` → step), conversion per client, and time between steps.
- A link from every session, call and intent to the end user's user page, and an MCP tab on the user page (sessions, calls, intents, clients).

# Part E — Common

## 21. Scripts

### 21.1 APIs

- `utils.knowledge.search(query, {libraries?, topK?, mode?, filters?, rerank?})`, `.answer(question, {...})`, `.fetch(id)`, `.upsert({library, uri, title, markdown, metadata?})`, `.remove({library, uri})`; capability `knowledge: "read" | "write"`.
- `utils.support.tickets.get/list/create/update`, `utils.support.reply(ticketId, {body, kind: "reply" | "note", status?})`, `utils.support.stats(...)`; capability `support: "read" | "write"`.
- `utils.aiClusters.list(...)`, `utils.aiClusters.metrics(...)`; capability `aiClusters: "read"`.
- `utils.mcp.calls(...)`, `utils.mcp.stats(...)` (reads, capability `mcp: "read"`), and `mcp.server(name, opts)` for hosted servers (§18.4).
- `capabilities("all")` includes the new capabilities (R-26).

### 21.2 Hook families (roles per R-36, added to `HookCatalog`, `hooks.json`, `index.d.ts` and 03 §6.2 by the build rows)

| Family | Role | Keyed | Sync | What |
|---|---|---|---|---|
| **support.messageReceived** | manipulator (pre) | no | yes, 2 s, fail-open | rewrite, tag, set type/priority, mark spam, or answer with an auto-reply before routing |
| **support.route** | provider | no | yes, 1 s, fail-open | assignee/team/priority after the rules |
| **support.agentReply** | manipulator (post) | no | yes, 2 s, fail-closed (blocks the AI reply and hands off) | rewrite or block an AI reply |
| **support.ticketCreated**, **support.ticketChanged**, **support.slaBreached**, **support.csatReceived** | trigger | no | `.background` | observe |
| **knowledge.source** | manipulator (adapter) | yes (`kind`) | job context, 60 s per page | fetch documents for `script` sources with a cursor |
| **knowledge.beforeIndex** | manipulator (pre) | no | yes, 5 s, fail-open | rewrite markdown, add metadata, drop a document |
| **knowledge.rerank** | provider | no | yes, 2 s, fail-open (keeps the fused order) | custom reranking of candidates |
| **knowledge.retrieved** | trigger | no | `.background` | observe searches |
| **ai.clusters.assigned** | trigger | no | `.background` | an item joined a cluster (alerts on a topic) |
| **mcp.tool** | manipulator (adapter) | yes (`<server>/<tool>`) | yes, tool timeout [30 s] | a hosted server's tool handler |
| **mcp.resource**, **mcp.prompt** | manipulator (adapter) | yes | yes | hosted resources and prompts |
| **mcp.authenticate**, **mcp.identify** | provider | yes (`server`) | yes, 1 s | hosted-server auth; identity for monitored servers |
| **mcp.callRecorded** | trigger | no | `.background` | observe captured calls |

### 21.3 Types

Added to `packages/script-types/index.d.ts` and the 03 §7 block together by the rows that build each API (#506 knowledge, #521 support, #526 clusters, #533 hosted servers, #534 MCP reads); shown here unchecked until then (hooks-dts stays green because no `HookPoint` is declared before those rows):

```ts nocheck planned script API (R-44): lands in packages/script-types/index.d.ts and the 03 §7 block with #506, #521, #526, #533 and #534
interface KnowledgeHit {
  chunkId: string; library: string; documentId: string; title: string; headingPath: string; uri: string | null;
  text: string; charStart: number; charEnd: number;
  scores: { bm25: number | null; vector: number | null; fused: number; rerank: number | null }; rank: number;
}
interface KnowledgeSearchOptions {
  libraries?: ReadonlyArray<string>; topK?: number; mode?: "hybrid" | "vector" | "bm25"; rerank?: boolean;
  filters?: { sourceIds?: ReadonlyArray<string>; documentIds?: ReadonlyArray<string>; uriPrefix?: string; metadata?: JsonObject };
}
interface KnowledgeApi {
  search(query: string, opts?: KnowledgeSearchOptions): Promise<ReadonlyArray<KnowledgeHit>>;
  answer(question: string, opts?: KnowledgeSearchOptions & { alias?: string; history?: ReadonlyArray<{ role: "user" | "assistant"; content: string }> }): Promise<{ answer: string; answered: boolean; citations: ReadonlyArray<{ n: number; chunkId: string; title: string; uri: string | null }> }>;
  fetch(id: string): Promise<{ id: string; title: string; uri: string | null; text: string; metadata: JsonObject }>;
  upsert(doc: { library: string; uri: string; title: string; markdown: string; metadata?: JsonObject }): Promise<{ documentId: string; status: "pending" | "indexed" | "skipped" }>;
  remove(doc: { library: string; uri: string }): Promise<{ removed: boolean }>;
}
type TicketStatus = "new" | "open" | "pending" | "on_hold" | "solved" | "closed" | "spam";
interface Ticket {
  id: string; number: number; type: string; subject: string; status: TicketStatus; priority: 1 | 2 | 3 | 4 | 5;
  channel: string; source: string; assigneeId: string | null; teamId: string | null; tags: ReadonlyArray<string>;
  requester: { userId: string | null; appUserId: string | null; contactId: string | null; verified: boolean };
  aiState: "none" | "handling" | "handed_off" | "resolved"; customFields: JsonObject; createdAt: EpochMs; updatedAt: EpochMs;
}
interface SupportApi {
  tickets: {
    get(id: string): Promise<Ticket | null>;
    list(q?: { status?: TicketStatus | ReadonlyArray<TicketStatus>; requester?: string; tag?: string; limit?: number; cursor?: string }): Promise<{ items: ReadonlyArray<Ticket>; cursor: string | null }>;
    create(t: { requester: { appUserId?: string; email?: string; name?: string }; subject?: string; message: string; type?: string; priority?: 1 | 2 | 3 | 4 | 5; tags?: ReadonlyArray<string>; channel?: string }): Promise<Ticket>;
    update(id: string, patch: Partial<Pick<Ticket, "status" | "priority" | "type" | "tags" | "assigneeId" | "teamId" | "customFields">>): Promise<Ticket>;
  };
  reply(ticketId: string, msg: { body: string; kind?: "reply" | "note"; status?: TicketStatus }): Promise<{ messageId: string }>;
  stats(q: { since: EpochMs; until?: EpochMs; groupBy?: "channel" | "type" | "team" | "assignee" | "day" }): Promise<JsonValue>;
}
interface McpToolDefinition { description: string; input: JsonObject; output?: JsonObject; annotations?: JsonObject }
interface McpHostedServer {
  tool(name: string, def: McpToolDefinition, handler: (args: JsonObject, ctx: { user: { appUserId: string | null } | null; sessionId: string | null }) => Promise<JsonValue> | JsonValue): McpHostedServer;
  resource(uriTemplate: string, def: { name: string; mimeType?: string; description?: string }, handler: (uri: string) => Promise<{ text?: string; blob?: string; mimeType?: string }>): McpHostedServer;
  prompt(name: string, def: { description?: string; arguments?: ReadonlyArray<{ name: string; required?: boolean }> }, handler: (args: JsonObject) => Promise<ReadonlyArray<{ role: "user" | "assistant"; text: string }>>): McpHostedServer;
}
interface Utils {
  knowledge: KnowledgeApi;
  support: SupportApi;
  aiClusters: {
    list(q?: { space?: "ai" | "mcp_intent" | "support" | "knowledge_gaps" }): Promise<ReadonlyArray<{ id: string; title: string; size: number; status: string }>>;
    metrics(q: { clusterIds?: ReadonlyArray<string>; since: EpochMs; interval?: "hour" | "day" }): Promise<JsonValue>;
  };
  mcp: {
    calls(q: { server?: string; tool?: string; status?: string; since: EpochMs; limit?: number }): Promise<JsonValue>;
    stats(q: { server?: string; since: EpochMs; groupBy?: "tool" | "client" | "intent" | "day" }): Promise<JsonValue>;
  };
}
interface Capabilities { knowledge?: "read" | "write"; support?: "read" | "write"; aiClusters?: "read"; mcp?: "read" }
declare const mcp: { server(name: string, opts?: { title?: string; version?: string; auth?: "none" | "bearer" | "jwt" | "ket_user_token" | "script" }): McpHostedServer };
```

## 22. Data model

**Analytics (ClickHouse, DuckDB and Doris; parity per 11 §4; `-- ket:sql_exposed` and `-- ket:dsr` headers on every new table):**

| Table | Engine (CH) | DSR | Notes |
|---|---|---|---|
| `knowledge_chunks` | `ReplacingMergeTree(version)` | `subject_user_id` | §6.1 |
| `knowledge_term_stats` | `SummingMergeTree` | exempt (aggregate) | §6.1 |
| `knowledge_queries` | `MergeTree`, TTL by retention | `user_id` | §9.1 |
| `support_texts` | `ReplacingMergeTree(version)` | `user_id, app_user_id, anonymous_id` | ticket message text mirror for search and clustering (ngram index like `feedback_texts`), embeddings for `support` clusters; notes excluded |
| `ai_cluster_items` | `ReplacingMergeTree(version)` | `user_id` | §17.4 |
| `mcp_calls` | `MergeTree`, TTL by retention | `user_id, app_user_id` | §19.1 |
| `events` | unchanged | | the `$ticket_*`, `$help_*` and `$mcp_*` events |

**App DB (Postgres, SQLite, Turso; adapter-neutral per 01 §5.3):**

| Table | Id | Notes |
|---|---|---|
| `knowledge_libraries`, `knowledge_sources`, `knowledge_documents` | `kbl_`, `kbs_`, `kbd_` | §3 |
| `tickets`, `ticket_messages`, `ticket_participants` | `tkt_`, `tkm_` | §10–§11; participants: CC emails and chat members |
| `support_contacts` | `ctc_` | §10.3 |
| `support_channels` | `spc_` | §12 |
| `canned_replies` | `cnr_` | §11 |
| `support_fields`, `support_tags` | (composite keys) | §11 |
| `sla_policies`, `business_hours` | `sla_`, `bhr_` | §13 |
| `support_routing_rules`, `support_member_profiles` | `srr_` | §13.3 |
| `help_centers`, `help_collections`, `help_articles`, `help_article_versions` | `hlp_`, `hca_` (articles), `hcc_` | §15 |
| `ai_clusters`, `ai_cluster_runs` | `aic_`, `acr_` | §17.4 |
| `mcp_servers`, `mcp_tools` | `mcs_` | §18, §19.1 |
| `feedback.ticket_id` | | §10.2 |
| `api_keys.knowledge_libraries`, OAuth grant `knowledge_libraries` | | §8.5 |
| settings | | env `support.*`, `knowledge.*`, `ai.clusters`, `mcp.*` (JSON settings columns that exist) |

Object storage prefixes: `knowledge-files`, `support-media` (DSR-registered, retention per env).

## 23. Ops

All are in the Op registry (REST, MCP, the agent's tools, scripts where noted), R-3. Routes are under `/api/v1/environments/:env_id` unless noted.

| Op | Permission | What |
|---|---|---|
| `knowledge_libraries.list/get/create/update/delete/copy/reindex` | `knowledge:read` / `knowledge:write` / `knowledge:delete` | §3, §5.4 |
| `knowledge_sources.list/get/create/update/delete/run/runs` | `knowledge:read` / `knowledge:write` | §4 (`run` = refresh now) |
| `knowledge_documents.list/get/upsert/delete/upload` | `knowledge:read` / `knowledge:write` | §3, §4.5; `upload` is `rest`-only (multipart) |
| `knowledge.search`, `knowledge.answer`, `knowledge.fetch` | `knowledge:read` (or a library-scoped key) | §7 (scripts: `utils.knowledge`) |
| `knowledge.usage`, `knowledge.unanswered`, `knowledge.unanswered_dismiss`, `knowledge.playground` | `knowledge:read` (dismiss: `knowledge:write`) | §9 |
| `knowledge.connect_snippet` | `knowledge:read` | §8.1 client configs |
| `tickets.list/get/create/update/delete/merge/split/link/snooze/bulk_update` | `support:read` / `support:write` / `support:delete` | §10–§11 |
| `ticket_messages.list/create/update/delete` | `support:read` / `support:write` | replies and notes; `create` with `kind = reply` sends through the channel |
| `tickets.ai_draft`, `tickets.ai_summarize`, `tickets.ai_handoff` | `support:write` | §14.3 |
| `support_contacts.list/get/update/link/merge` | `support:read` / `support:write` | §10.3 |
| `support_channels.list/get/create/update/delete/test/setup_guide` | `support:read` / `support:admin` | §12 (`setup_guide` returns Slack manifest, Teams package, DNS/forwarding steps) |
| `canned_replies.list/get/create/update/delete/render` | `support:read` / `support:write` | §11 |
| `support_fields.*`, `support_tags.*` | `support:read` / `support:admin` | §11 |
| `sla_policies.list/get/create/update/delete/reorder`, `business_hours.list/get/create/update/delete` | `support:read` / `support:admin` | §13 |
| `support_routing_rules.list/get/create/update/delete/reorder/test` | `support:read` / `support:admin` | §13.3 (`test` runs a ticket through the rules) |
| `support_member_profiles.get/update`, `support.set_availability` | `support:read` / `support:write` (own) / `support:admin` (others) | §13.3 |
| `support_settings.get/update` | `support:read` / `support:admin` | widget, agent, survey tickets, auto-close, budgets |
| `support.stats` | `support:read` | §16 |
| `help_centers.list/get/create/update/delete`, `help_collections.*`, `help_articles.list/get/create/update/delete/publish/unpublish/translate/versions` | `support:read` / `support:write` | §15 |
| `help_centers.search`, `help_centers.ask` | public on the help center routes; `support:read` via REST | §15 |
| `ai_cluster_settings.get/update` | `ai:read` / `ai:admin` | §17.2 |
| `ai_clusters.list/get/update/merge/archive/accept/reject/create_topic/backfill/runs` | `ai:read` / `ai:write` (`ai:admin` for backfill) | §17.3–§17.4 |
| `ai_clusters.metrics`, `ai_clusters.samples` | `ai:read` | §17.5 |
| `ai_requests.list` (extended) | existing | `cluster_id` filter |
| `mcp_servers.list/get/create/update/delete/setup_guide` | `mcp_servers:read` / `mcp_servers:write` / `mcp_servers:delete` | §18 (guide per capture mode and SDK) |
| `mcp.tools`, `mcp.failures`, `mcp.clients`, `mcp.intents`, `mcp.sessions`, `mcp.session`, `mcp.calls`, `mcp.stats` | `analytics:read` | §20 (scripts: `utils.mcp`) |
| `mcp_hosted.list/get/test` | `mcp_servers:read` / `mcp_servers:write` | §18.4 (servers come from script deploys) |

Public endpoints outside `/api/v1`: the widget routes of §12.1, the inbound webhooks of §12.2–§12.3 (under `/integrations/<kind>/<int>/…`, 12 §2.2), the help center site (§15), `/mcp/knowledge/…` (§8.1), `/mcp-proxy/v1/…` (§18.2), `/mcp-hosted/v1/…` (§18.4), the CSAT page.

## 24. Permissions

- New permission resources (01 §4.5): `support` (`read`, `write`, `delete`, `admin`): tickets, replies, contacts, channels, SLAs, routing, help centers; `knowledge` (`read`, `write`, `delete`, `admin`): libraries, sources, documents, retrieval; `mcp_servers` (`read`, `write`, `delete`, `admin`): monitored and hosted MCP servers. Built-in roles: owner, admin and `project_admin` get all; `developer` gets `write` on all three; `analyst` gets `support:read`, `knowledge:read`, `mcp_servers:read`; `viewer` gets the `read` actions.
- Channel and routing configuration needs `support:admin`; replying needs `support:write`; requester email, phone and handles are PII and masked without `pii:read` (OD-26), as are ticket bodies' detected PII when the env policy says `mask_on_read`.
- AI clusters use the existing `ai` resource; MCP views use `analytics:read`.
- Library scopes on keys, virtual keys, aliases and OAuth grants (§8.5) narrow `knowledge:read`; they never widen it.

## 25. Privacy, PII and DSR

- **Tickets and messages** are DSR stores: export includes tickets, messages (requester-visible ones; internal notes are included as the controller's records only when the env setting `dsr.include_internal_notes` is on [off]), attachments, CSAT; erase deletes requester messages and attachments, replaces member replies' quoted requester text, removes contact rows, and keeps anonymized ticket metrics (`requester` cleared, body `[erased]`).
- **Knowledge:** ticket-derived documents and chunks carry `subject_user_id` and are deleted on erase; crawled, file and git content is business content (no subject). `knowledge_queries` rows are erased by `user_id`, and query text is masked at write.
- **AI clusters:** masking before any embedding or classification call (§17.2); `ai_cluster_items` erased by `user_id`; cluster titles and examples are regenerated after an erase that touched their examples.
- **MCP:** argument values are not stored by default (`shapes_only`); `masked` applies the env PII policy; `full` is an audited admin choice. `mcp_calls` and `$mcp_*` events are erased by user.
- **Channels:** chat-app and email content is processed by the vendor before reaching Ket; the env's generated subprocessor list (06 §5.13) lists every enabled support kind and the AI providers used by the support agent, clusters and knowledge.
- **Help center:** public analytics follow the consent of the snippet; `signed_in` help centers never expose articles to anonymous visitors.
- **Retention:** tickets per env setting (`support.retention_days` [none]), `support-media` with tickets, `knowledge_queries` and `ai_cluster_items` with the AI log retention, `mcp_calls` with the event retention.

## 26. Limits (defaults; env or instance settings)

| Area | Limit |
|---|---|
| Knowledge | ≤ 50 libraries per env; ≤ 1 000 000 chunks per library (≤ 200 000 without an approximate index, §6.2); crawl ≤ 10 000 pages per source, 2 req/s per host; files ≤ 50 MiB, ≤ 2 GiB per library; 4 concurrent source runs per env |
| Retrieval | `top_k` ≤ 50, candidates ≤ 200 per arm; search p95 design target 300 ms without rerank on 200 000 chunks (not measured); public library MCP 60 requests/min per IP |
| `ket_knowledge` | `max_uses` 3 (cap 20), 32 KB results per call |
| Support | ≤ 200 channels per env; messages ≤ 64 KiB markdown; attachments ≤ 25 MiB (widget 10 MiB), ≤ 10 per message; widget 30 messages/min per conversation; email 20 new tickets per sender per hour |
| Routing and SLA | ≤ 200 routing rules, ≤ 100 SLA policies per env; SLA job every minute |
| AI agent | `max_ai_turns` 4; per-env daily budget (no default cap; the env AI budgets apply) |
| Help center | ≤ 10 000 articles per help center; search 30 requests/min per IP; Ask AI 10 requests/min per IP |
| AI clusters | sample 10 % (production), daily cap 5 000 items, ≤ 500 active clusters per space |
| MCP capture | proxy request bodies ≤ 4 MiB, upstream timeout 60 s (streams: idle 300 s); `args_shape` ≤ 4 KiB; ≤ 100 monitored servers per env |

## 27. Dashboard (08, `apps/web/DESIGN.md`)

- **Navigation.** The Feedback item becomes **Inbox** (tabs: Inbox | Clusters); new items **Help center** and **Knowledge**; the AI section gains a **Clusters** tab on the AI requests page; the Analytics section gains **MCP** (tabs: Tools | Clients | Intents | Sessions | Servers). Sub-pages are tabs, never nested rows (DESIGN.md).
- **Inbox.** Linear-style list with views on the left rail of the page (My open, Unassigned, Breaching soon, Pending, AI handling, All, saved views), keyboard-first (J/K, E solve, A assign, L tags, P priority, S snooze, R reply, N note, Cmd+Enter send), SLA chips with time left, channel icons (brand logos), requester, preview, assignee avatar, AI state badge; bulk bar (#330).
- **Ticket view.** Thread (requester messages, public replies, internal notes on a tinted surface, events as one-line system rows, AI messages with citation chips), composer with Reply / Note toggle, canned replies picker, "Draft with AI" and quick actions, channel-aware preview, send-and-status split button; the right sidebar: requester (user card with verified badge and user page link, contact handles, other tickets), context (recent events, replay link with a thumbnail, errors, page, device, flags), ticket fields (status, priority, type, assignee, team, tags, custom fields — rarely used fields behind `+`), SLA timers, links (issue, cluster, feedback), AI summary. Presence avatars and typing indicator in the header. Agent changes show a summary with "Show changes" (DESIGN.md rule 6).
- **Support settings** (env settings → Support): Channels (catalog with logos, a setup wizard per kind with the generated Slack manifest / Teams package / DNS steps and a "Send test" step), SLA policies (ordered list, KEX editor with autocomplete, per-priority targets table), Business hours (weekly grid, holidays), Routing (ordered rules with a "Test with a ticket" panel), Canned replies (folders, editor with variable autocomplete and preview), Fields and tags, Ticket types, AI agent (mode per channel, libraries, persona prompt editor with test chat, handoff rules, context parts, budget), Widget (theme, context parts, CSAT), Member availability.
- **Help center.** Collections tree with drag reordering, article editor (markdown with live preview in the help center theme, locale tabs, version history with diff, schedule publish, SEO fields), site settings (theme from three inputs, domain, access, contact form, Ask AI), metrics tab.
- **Knowledge.** Library list (size, sources, freshness, hit rate sparkline); library page tabs: Sources (add source sheet per kind, runs with status and errors, Refresh now), Documents (table with status and chunk counts; a document drawer with its chunks and their headings), Settings (chunking, aliases, retrieval, access, answer prompt; changes that re-index say so in the confirm), Playground (query box, side-by-side stage columns: BM25, vector, fused, rerank with scores, then the answer with citations; "Save settings"), Usage (charts by actor and key, top and never-retrieved documents), Unanswered (clusters with examples and "Draft article"), Connect (MCP URL and client configs, key creation with library scope).
- **AI clusters.** Settings card (method, alias pickers, sampling, PII mode, opt-in), clusters table (title, items, share, cost, latency p95, error rate, eval score, feedback, trend sparkline; proposed topics with Accept / Edit / Reject), cluster page (metric cards with trends, samples list opening the request drawer, top users, aliases and models, "Open in request log").
- **MCP.** Tools table (calls, error rate, p95, clients) with a tool page (latency histogram, failing shapes table, per-client matrix, schema history); Clients (logos, versions, success); Intents (topics with tools used and success); Sessions (list and a timeline detail); Servers (capture modes with setup guides per SDK, proxy URL, identity rules editor with a JWT tester, hosted servers from scripts).
- **User page.** New tabs Tickets (and contact links) and MCP.
- **Constraints.** No page descriptions or "coming later" copy (owner rule). Vitest with the mocked API; Playwright screenshot reviews light and dark at 1280 and 1024; `break-ui` worst-case data for the inbox, ticket view and MCP tables.

## 28. Test plan (fakes for vendors only)

- **Fake vendors** (`Ket.Test.FakeSupport`, Bandit servers in the suite): Slack (Events API signatures, `chat.postMessage`, files, Socket Mode frames), Teams (Bot Connector JWT with a test signing key served as OpenID metadata, `replyToActivity`), Discord (Gateway frames over a local WebSocket, REST messages and threads), Telegram (webhook secret header, `sendMessage`), WhatsApp Cloud (signature, verify handshake, template sends, window errors), Postmark/Mailgun/SendGrid/SES inbound payloads (SNS signing with a test cert), an IMAP fake (a small in-test IMAP server or recorded sessions **[verify a test-friendly IMAP library]**), and the G email provider fakes for replies. Fixtures come from vendor docs examples; `429`/`Retry-After` and malformed payloads included.
- **Email:** MIME corpus (Gmail, Outlook, Apple Mail, multipart, inline images, attachments, forwarded, auto-replies, bounces) → threading, quote stripping, loop protection goldens.
- **Inbox migration:** feedback rows of every status migrate to tickets with the mapping; `feedback.update` writes through; triage and clusters tests of #91 unchanged and green.
- **SLA and routing:** property tests for due-time computation across business hours, holidays, DST changes and pauses; routing rules, round-robin fairness, `least_open`, availability and load caps; breach → alert incident through the #232 evaluator.
- **AI agent:** recorded model responses (OD-72, $0 evals): answer with citations, handoff on each trigger, guardrail block, tool handler use, draft mode never sends, budget exhaustion hands off.
- **Widget:** Playwright against a test page (open, send, SSE replies, reconnect with the conversation token, attachments, CSAT, article suggestions, context parts honour consent); size-limit for the chunk.
- **Help center:** server-rendered pages (HTML snapshots, `hreflang`, sitemap), access modes, search and Ask AI through fixture libraries, git mode round trip.
- **Knowledge:** crawler against a local fixture site (sitemaps, robots, canonical, redirects, 404 removal, conditional GET, `max_pages` order); file parser fixtures (PDF with and without text layer, DOCX headings and tables, CSV, MD, HTML, zip); git sources against the forge fakes of R-32 and a local Ket repo; tickets source masking. Chunker goldens. **Retrieval parity:** the same fixture corpus and queries give identical BM25 rankings (portable) and equal top-k vector results (exact) on ClickHouse, DuckDB and Doris (fakes for Doris as in R-25), with tolerance tests for native/approximate modes; RRF and rerank goldens; re-index version switch is atomic; tombstones hide deleted chunks before merges. ch-row-policy and analytics-dialect green.
- **Exposure:** MCP per-library endpoint against the MCP conformance harness of #108 (search, fetch, auth, public mode, scope refusal); `ket_knowledge` in all four client formats with streaming stitching (16 tests extended), citations, limits and the key ∩ alias ∩ request scope; scripts `utils.knowledge` with capability refusals; agent tool with recorded responses.
- **AI clusters:** deterministic fake embeddings (hash-seeded vectors with planted topics) → assignment, recluster, merge, naming with recorded responses; LLM classification batches and proposals with recorded responses; masking happens before the fake provider sees text (assert on the fake's request log); metrics joins on three backends; request-log filter.
- **MCP:** middleware tests per language against the official SDK's in-memory transport (each runs only when its opt-in toolchain is installed, owner rule); proxy against a fake upstream MCP server (Streamable HTTP with SSE, legacy SSE, batches, auth passthrough, resource metadata rewrite, timeouts, payloads byte-identical); OTel mapping goldens from fixture spans; hosted servers through the MCP conformance harness with script handlers; session derivation for stateless clients; identity rules (JWKS with a test key, introspection fake, hook); views compute on fixtures on three backends; funnels over tools.
- **Scripts:** hook families fire from their call sites with role semantics (R-36), fail modes tested; plan-types and hooks-dts green after the types land.
- **Dashboard:** Vitest with the mocked API for the inbox, ticket view, composer, settings editors, knowledge playground, cluster and MCP pages; screenshot reviews.

## 29. Docs (markdown, R-4)

- `docs/guides/support/`: inbox and tickets, channels (one page per kind with setup, verification and limits; email forwarding and DNS), SLAs and business hours, routing, canned replies and macros, the AI agent (modes, handoff, prompts, costs), help center (themes, domains, git mode), widget chat (SDK API, context, consent), reporting and CSAT, migrating from the feedback inbox.
- `docs/guides/knowledge.md`: libraries, sources, chunking and embeddings, storage per analytics backend (with the resolved **[verify]** notes and the approximate-index guidance), retrieval and tuning with the playground, access scopes, MCP endpoints, `ket_knowledge`, scripts, usage and unanswered questions.
- `docs/guides/ai-clusters.md`: methods, settings, privacy, metrics, request-log filter.
- `docs/guides/mcp-analytics.md`: the four capture modes, one page per SDK middleware, the proxy (auth and OAuth notes), OTel attributes, hosted servers in scripts, identity rules, views.
- Script reference pages for `utils.knowledge`, `utils.support`, `utils.aiClusters`, `utils.mcp`, `mcp.server` and the new hook families (generated with #121).

## 30. Risks and open questions (defaults chosen)

Risks

- Vector search performance differs per backend and version; exact scans grow linearly. Mitigation: the approximate index per library above 200 000 chunks, `[verify]` resolved per backend, limits enforced, docs guidance.
- Chat-app platforms change APIs and policies (WhatsApp windows and pricing, Discord intents, Teams bot registration). Mitigation: fakes from docs, `integrations.test`, health checks, `degraded` status with the vendor's message.
- An AI agent answering customers can be wrong. Mitigation: `draft` default, citations, `min_score` handoff, guardrails, `support.agentReply` hooks, AI resolution metrics with reopen tracking.
- Email loops and spam. Mitigation: loop headers, per-sender caps, spam thresholds, no auto-acks to automated senders.
- Proxying OAuth-protected MCP servers can break token audience checks. Mitigation: `rewrite_resource` option, the SDK middleware as the recommended mode for OAuth servers.

Open questions (owner), with the defaults this plan implements

1. Feedback rows become tickets one-to-one; survey responses only with text or a detractor score; estimated feedback and test responses never.
2. Feedback's workflow fields (status, assignee, priority, tags) move to the ticket and stay readable through `feedback.*` Ops; ticket statuses are `new`, `open`, `pending`, `on_hold`, `solved`, `closed`, `spam`, with auto-close 7 days after `solved`.
3. Libraries are env-scoped with a copy Op; chunks are never shared across envs.
4. Default chunking: markdown splitter, 512 tokens, 64 overlap; default retrieval hybrid RRF (k 60, equal weights), `top_k` 8, no reranker.
5. Vectors are L2-normalized at write so cosine ranking is an inner product on every backend; the approximate index is optional per library and automatic above 200 000 chunks.
6. BM25 is Ket-tokenized and computed in SQL on all three backends (portable baseline); native full-text indexes are optional accelerations behind a parity test.
7. Ticket-derived knowledge is opt-in per library, PII-masked, condensed to Q&A by default, and erased with the requester.
8. Library access defaults to `private`; `public` libraries serve the MCP endpoint without a token, rate-limited.
9. The support agent defaults to `draft` on new channels; `autopilot` is an explicit choice per channel; 4 AI turns before handoff; auto-solve after 48 h of requester silence.
10. Two-way chat apps are new integration kinds (`slack_app`, `msteams_bot`, `discord_bot`, `telegram_bot`, `whatsapp_cloud`); the outgoing notification kinds of 12 §4.3 are unchanged. Added: Slack Socket Mode, the Slack member mirror, SendGrid and raw-MIME inbound, contacts, CSAT through the built-in survey, git mode and AI translation for help center articles, `knowledge.unanswered` with "Draft article", and the playground's stage view.
11. The help center is server-rendered HTML without a client framework, on Ket's host or a custom domain (TLS by the self-hoster).
12. AI clusters are off per env until enabled; default method embeddings, items generations, last user message, 10 % sampling in production, daily cap 5 000; `Ket.Feedback.Clusters` is generalized into `Ket.Clusters` without changing #91 behaviour.
13. MCP arguments are stored as shapes only by default; intent inference is off and samples 10 % when on; the `ket_intent` argument injection is opt-in in the middleware.
14. MCP sessions for stateless clients are derived with a 30-minute gap per server, client and user.
15. New permission resources `support`, `knowledge` and `mcp_servers`; AI clusters use `ai`; MCP views use `analytics:read`.
16. All rows #500–#537 are v1 rows of Milestone N, built after K, L and M (owner order); they join the release gate of N.
