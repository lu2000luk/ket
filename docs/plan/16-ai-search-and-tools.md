# 16 — AI search engines, Ket-managed tools, tool-call hooks and benchmark routing

Status: v1 plan · 2026-11-30. Owner rulings R-34 and R-35 (10-decisions Part 2). Roadmap track **J** (09, #300–#324). This file is binding for the search engine registry and its common result model, script-registered search engines, the provider built-in search for scripts and clients, the Ket-managed `ket_search` tool, the tool loop and the tool-call hooks (trigger, processor, handler) (R-34, §1–§12), and for benchmark and provider data sources (Artificial Analysis, OpenRouter, Ket evals and measurements) in routing, pick results with fallback chains and the script HTTP response cache (R-35, §13–§15). Where it disagrees with 04 §2.2, §7.1–§7.3, §25.2 (web plugin as built), 03 §5.5, §6.2 or 08 §2.5, this file wins; those sections point here.

Why a new file: the R-34 requests share one piece of machinery (a Ket-side loop that runs tools for the model between upstream rounds and stitches the rounds into one client response), and the R-35 requests feed the same pick hooks (models, providers, search engines); together they touch 03, 04, 08 and 12 at once.

**Hook ids in this file are written in bold, not as code**, until #303, #307, #308, #309 and #318 add them to `packages/script-types/hooks.json`: the plan-registry check (01 §3.4) reads every code span that looks like a hook id, so code spans would break master's CI before the server has the families. Script API paths with arguments (for example `ai.toolCall(pattern).process`) are not hook ids and stay code. The type sketches are `ts nocheck` blocks for the same reason; the authoritative `.d.ts` (03 §7) changes with those rows. Types that need no hook family (`FetchCacheOptions`, `ModelPick` with `disableFallbacks`, `SearchEnginePick`, the benchmark types) are already in both `.d.ts` copies, marked planned.

## 1. Goals and non-goals

Goals

- **G1 More engines.** Sixteen search engine kinds (the five of today plus Parallel, Perplexity Search, Firecrawl, Linkup, You.com, DeepSeek Search, Nimble, Keenable, Octen, TinyFish and Ceramic) and engines registered by scripts, each with its logo, mapped to one result model with an answer/summary, highlights and page content.
- **G2 Built-in search for scripts.** Scripts that call models (`ai.complete`, `ctx.textModelInference` of R-29, or their own `/ai/v1` calls) turn on the provider's own search (OpenAI, Anthropic, Gemini, xAI, Perplexity, DeepSeek, OpenRouter) with one setting, with search units and cost captured, and a defined fallback where the provider has none.
- **G3 `ket_search`.** Any client (OpenAI Chat, Responses, Anthropic Messages, Gemini) asks Ket to manage a `web_search` tool: the model decides when to search, Ket runs the search through the env's engines with routing and fallback, feeds the results back and keeps going until the model answers, streaming progress and the answer, with model and search cost on one request row.
- **G4 Tool-call hooks.** Scripts observe tool calls (trigger), rewrite or block them and their results (processor), or execute them inside Ket so the client never sees the call (handler), on the same loop as G3.

Non-goals

- No web crawler or index of Ket's own; Ket calls engines.
- No HTML-to-text extraction of Ket's own: page content comes from engines that return it (§3.2), and `web_fetch` (§5.2) needs an engine with a fetch endpoint.
- No tool loops inside Realtime sessions (04 §25.7) or native provider batches (04 §25.6; Ket tools force the emulated batch mode).
- No sandboxing of tool handlers beyond the script runtime's limits: script authors are trusted admins (R-1). Tool **arguments** are model output steered by untrusted end users and are treated as untrusted input (§6.9).
- No benchmarks run by agents (owner rule); the loop overhead budget gets a harness only.

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| `web` plugin | `Ket.AI.Plugins.Web`, 04 §25.2 as built (#163) | native search per target or one external search injected into the system prompt, citations in every client shape; gains `mode: "tool"` (§5.1) |
| Search providers | `Ket.AI.SearchProvider` (`ai_search_providers`, project-level, slug key), `Ket.AI.Search` (`query/4`, five kinds, `{url, title, snippet}` results), Ops `ai_search_providers.list/get/create/update/delete/test` | the registry grows kinds, settings, prices and capabilities (§3) |
| Native search detection | `Web.native?/3`: OpenRouter, any `openai` apiType on Responses, OpenAI Chat models with `search` in the id, Anthropic, Gemini | replaced by the catalog capability `native_search` (§4.2): today every `openai`-type provider on Responses (Groq, vLLM, …) counts as searching |
| Dashboard | `/ai/search-providers` (DataGrid, Engine select with the five kinds, no logos), `components/brand-icons.tsx` (simple-icons 16.38.0 paths, `kindIcon`) | §10 |
| Units and cost | `%Usage{search_units}`, catalog `price_search_unit`, request event `search_requests`, `search_cost_micros`, `web_engine`; CH `ai_requests.units_search` | the same fields, summed over rounds (§7) |
| IR tool blocks | `{:tool_use, id, name, input_map}`, `{:tool_result, id, name, [Block], is_error}` (04 §5.2) | the loop appends rounds in the IR and re-encodes per round |
| Script inference | `ai.complete` (master); `ctx.textModelInference` (R-29, roadmap #218 on branch plan/g) | §4.4 |
| Hook output cache, alias placeholders | R-27 (roadmap #209/#210, branch plan/r27) | §6.8 |
| External script sources | R-30, 12 §5 (#233): only hooks no call site waits on | §6.10 |

## 3. Search engines

### 3.1 Common result model (`Ket.AI.Search.Response`)

Every engine call, built in or scripted, returns this shape; the formatter (§5.5), the citations, the hooks and the Op all read it.

```ts nocheck planned shape (R-34): lands in @ket/script-types with #300
interface SearchResponse {
  query: string;                     // what was sent (after beforeQuery rewrites)
  engine: string;                    // "<kind>:<slug>", "script:<slug>" or "native:<provider>"
  answer?: { text: string; citations?: number[] };   // engine-generated answer over the results (indexes into results)
  results: SearchResult[];
  usage: { searchUnits: number; costMicros?: number; upstreamCostMicros?: number; estimated?: boolean };
  latencyMs: number;
  cached: boolean;
  warnings?: string[];               // e.g. "content_unsupported", "answer_unsupported", "query_truncated"
}
interface SearchResult {
  url: string; title: string;
  snippet?: string;                  // short text near the match (≤ 1 000 chars kept)
  highlights?: string[];             // query-relevant excerpts (≤ 8 × 1 000 chars)
  summary?: string;                  // per-result, query-focused summary written by the engine
  content?: string;                  // page text or markdown (≤ settings.content_max_chars, default 8 000)
  publishedAt?: string; author?: string; siteName?: string; favicon?: string;
  score?: number;                    // engine score as given (scales differ; never compared across engines)
  rank: number;                      // 1-based position after merge and afterResults
  sourceEngine: string;              // which engine produced it (merge mode)
}
```

Request options (the same for the Op, scripts, `ket_search` and the `web` plugin's external engine): `max_results` (1–20, default 5), `content` (`"snippets"` default, `"highlights"`, `"full"`), `answer` (boolean, default false), `include_domains`, `exclude_domains` (≤ 100 each), `recency` (`hour|day|week|month|year`) or `after`/`before` (dates), `country`, `language`, `safe` (boolean), and `mode` (an engine-specific depth: `fast`, `standard`, `deep`; mapped per kind, §3.2). An option the engine cannot honour is dropped with a `warnings` entry; `content: "full"` on an engine without contents falls back to highlights, then snippets. Caps: 2 KB per title/URL, the per-field limits above, 64 KB per response after formatting (§5.5).

### 3.2 Engine kinds (API reality checked 2026-11-30)

Every kind below has a public, documented API on its vendor's site; nothing is inferred from third-party integrations. Prices are the vendors' list prices on that date and are only the **defaults** of a provider row (§3.6); `[verify]` marks what the live smoke (#315) re-checks before release. Kind ids are lowercase and stable.

| Kind | Endpoint · auth | Fills | Options mapped | Default price | Batch · logo |
|---|---|---|---|---|---|
| `exa` | `POST https://api.exa.ai/search` · `x-api-key` | snippet; `highlights` (`contents.highlights`); `content` (`contents.text`); per-result `summary` (`contents.summary`); `answer` via `POST /answer` (separate call, opt-in) | `numResults`, `type` (instant/fast/auto/deep from `mode`), include/exclude domains, published date range | per 1 000 requests: instant $4, fast/auto $7, deep $12; +$1 per 1 000 results past 10; summaries +$1 per 1 000 pages; `/answer` $5 per 1 000 | #300 · vendor mark (not in simple-icons) |
| `tavily` | `POST https://api.tavily.com/search` · Bearer | snippet (`content`); highlights (`chunks_per_source` 1–3); `content` (`include_raw_content: "markdown"`); `answer` (`include_answer`); `score`, `published_date` | `max_results`, `search_depth` (basic/fast/advanced from `mode`), domains, `time_range`, `country` | 1 credit per basic/fast search, 2 per advanced (price per credit set by the admin, default $0.008) | #300 · vendor mark |
| `brave` | `GET https://api.search.brave.com/res/v1/web/search` · `X-Subscription-Token` | snippet (`description`); highlights (`extra_snippets`, ≤ 5); `content` via the LLM Context endpoint `/res/v1/llm/context` **[verify shape]**; `answer` via `/res/v1/chat/completions` model `brave` (opt-in) | `count`, `country`, `search_lang`, `freshness`, `safesearch`; domains as `site:` operators | search $5 per 1 000; answers $4 per 1 000 + $5 per million tokens. The old summarizer endpoint is not used (unclear status) | #300 · simple-icons `brave` |
| `serper` | `POST https://google.serper.dev/search` · `X-API-KEY` | snippet (`organic[].snippet`, `date`); `answer` from `answerBox` when Google shows one **[verify field]**; knowledge graph description as a first result | `num`, `gl`, `hl`, `tbs` from `recency`; domains as `site:` | 1 credit per query ($0.30–$1.00 per 1 000 by pack; default $1) | #300 · vendor mark |
| `searxng` | `GET <base>/search?format=json` (self-hosted; JSON must be enabled in `settings.yml`, else 403) · optional Bearer | snippet (`content`); `answer` from `answers[]`; infobox as a first result; `score`; date from `pubdate` or `publishedDate` | `language`, `time_range`, `safesearch`, `categories`; domains as `site:` | free (self-hosted) | #300 · simple-icons `searxng` |
| `parallel` | `POST https://api.parallel.ai/v1/search` · `x-api-key` | highlights (`excerpts[]`, markdown, always on); `publish_date` | `search_queries: [query]` (required) and `objective` (the model's question when known), `mode` (turbo/fast/basic/advanced), `advanced_settings.max_results`, `source_policy` (domains, `after_date`), `location`; `max_chars_total` from the content cap | $1 per 1 000 requests (10 results included), +$1 per 1 000 extra results | #300 · vendor mark from parallel.ai/brand |
| `perplexity` | `POST https://api.perplexity.ai/search` · Bearer (the raw Search API, not Sonar) | snippet; `date`, `last_updated` | `max_results` (1–20), `search_type` (`fast` from `mode`), `country`, `search_language_filter`, `search_domain_filter` (`-` prefix excludes), `search_recency_filter`, date filters | $5 per 1 000 (fast $1) | #300 · simple-icons `perplexity` |
| `firecrawl` | `POST https://api.firecrawl.dev/v2/search` · Bearer | snippet (`description`); `content` (`scrapeOptions.formats: ["markdown"]`, per result); also the fetch endpoint for `web_fetch` **[verify path `/v2/scrape`]** | `limit`, `sources` (web, news), include/exclude domains (not both), `tbs` from `recency`, `location` | 2 credits per 10 results + 1 credit per scraped page (default $0.0053 per credit, Standard plan) | #300 · vendor mark from firecrawl.dev/brand |
| `linkup` | `POST https://api.linkup.so/v1/search` · Bearer | `outputType: searchResults` → results with `content` (full page or long excerpt **[verify]**), `favicon`, `publishedAt`; `outputType: sourcedAnswer` → `answer` + sources (when `answer: true`) | `q`, `depth` (flash/fast/standard/deep), `maxResults`, domains, `fromDate`/`toDate` | $0.005 per call ($0.006 with answer); deep $0.05 ($0.055) | #300 · vendor mark |
| `you` | `POST https://ydc-index.io/v1/search` · `X-API-Key` | snippet (`description`, `snippets[]`); highlights (`extraction.extraction_mode: highlights`); `content` (`full_page`, markdown); `page_age`, `favicon_url` | `count` (≤ 50 with highlights), `freshness`, `country`, `language`, include/exclude domains, `safesearch` | $5 per 1 000 calls; +$1 per 1 000 pages fetched live | #300 · vendor mark |
| `deepseek` | `POST https://api.deepseek.com/v1/tools/search` · Bearer | snippet (100–200 chars); per-result `summary` (600–800 chars, query-focused: the "search summary"); `content` (`need_content`); `rerank_score`, `site_name`, `site_icon`, `date`; fetch `POST /v1/tools/fetch` for `web_fetch` | `count` (1–50), `ori_question` (the user's question), operators `site:`/`-site:`/`after:`/`before:`/`lang:`; the query is cut to 128 characters (`query_truncated` warning) | $0.75 per 1 000 successful requests (empty results free), fetch the same | #300 · simple-icons `deepseek` |
| `nimble` | `POST https://sdk.nimbleway.com/v2/search` · Bearer | snippet (`description`); `content` (`full_content: true`) | `max_results`, `search_depth` (lite/standard), `focus`, `time_range` or dates, domains, `safe_search` | per 1 000: lite $1.10, standard $5; full content +$1 per 1 000 URLs | #301 · vendor mark |
| `keenable` | `POST https://api.keenable.ai/v1/search` · `X-API-Key` (or Bearer); keyless `POST /v1/search/public` with `X-Keenable-Title`, rate-limited per IP | snippet (markdown, `snippet_max_length` up to 10 000, so it doubles as `content`); `published_at` | `mode` (pro/realtime), `max_results` (1–50), `site`, `exclude_domains`, `published_after/before` | $4 per 1 000 (100 000 free per month per org); keyless free | #301 · vendor mark |
| `octen` | `POST https://api.octen.ai/search` · Bearer or `x-api-key` | highlights (`highlight`, on by default); `content` (`full_content`, text or markdown); `authors`, `time_published`, `favicon` | `count` (1–100), domains, time range, `language`, `safesearch` | $1 per 1 000; full content $0.50 per 1 000 results past the first 10 | #301 · vendor mark |
| `tinyfish` | `GET https://api.search.tinyfish.ai?query=…` · `X-API-Key` | snippet; `date` (news, some web), `site_name`; research papers add `authors`, `venue`, `pdf_url` | `purpose`, `location`, `language`, domains, `recency_minutes` or dates, `domain_type` (web/news/research_paper), `page`; no result count (Ket truncates) | **unclear**: docs say free up to 12 000 requests per day then wallet billing at an unstated price; default $0 and the admin sets it | #301 · vendor mark |
| `ceramic` | `POST https://api.ceramic.ai/search` · Bearer | snippet (`description`, 1 000–8 000 chars, so it doubles as `content`) | `maxResults` (1–20), `maxDescriptionLength`; no filters. Lexical, English pages only: the injected tool description asks the model for keyword queries | $0.25 per 1 000 (1 000 free) | #301 · vendor mark |
| `script` | a script's **ai.search.provider:&lt;slug&gt;** handler (§3.4) | whatever the script returns, declared in its definition | all options passed through | the definition's price, or the returned `costMicros` | #303 · the definition's Lucide icon name |

DeepSeek also has built-in chat search (§4.2); the `deepseek` kind is its standalone Search API. Engines dropped: none; the owner's "custom provider via scripts" is the `script` kind. Engines that also answer or research through separate APIs (Exa Research, Linkup structured output, Octen and You.com answer endpoints, Nimble agents, Perplexity Agent API) are out of scope beyond the `answer` mappings above (the model does the answering).

Wire details per kind live in a data file, `server/priv/ai/search_engines.json` (kind → default base URL, auth header, capabilities, option map, default prices with the date read, logo key), like `presets.json` for AI providers: adding a kind with the same request/response shape as an existing one is data plus one mapper module (`Ket.AI.Search.Kinds.<Kind>`).

### 3.3 Provider rows

`ai_search_providers` keeps its key (project, slug) and gains:

- `kind` values of §3.2;
- `settings` per kind, validated by the kind's schema: `max_results`, `mode`, `content_default`, kind extras (Tavily `chunks_per_source`, Keenable `keyless`, SearXNG `categories`, Parallel `objective_from_question`), `content_max_chars` (default 8 000);
- `pricing` (micro-USD, replaces the single `price_micros`, which migrates to `pricing.request`): `request` and `modes` (per `mode`), `included_results` and `extra_result`, `content_page`, `answer`, `credit` (for credit-billed kinds, with the kind's credits-per-call table);
- `script_slug` for kind `script`.

The key stays the project secret `ai_search_<slug>_key` per environment; keyless kinds are SearXNG and Keenable's public endpoint. Ops `ai_search_providers.*` keep their names and permissions (`ai:read` / `ai:admin`); `test` returns the normalized `SearchResponse` and the kind's capabilities.

### 3.4 Script-registered engines

A script registers an engine with `ai.search.provider(slug, definition).query = handler` (JS) or the same hook id from an Elixir module (03 §13). Hook id **ai.search.provider:&lt;slug&gt;**, sync only (no `.background`), one handler per slug per env, the owner's suggested name. The definition is extracted into the manifest at deploy: `label`, `icon` (a Lucide name), `capabilities` (`snippets`, `highlights`, `content`, `summary`, `answer`, `fetch`), `configSchema` (JSON Schema of the row's `settings`; fields with `format: "ket-secret"` take a secret reference, R-28's rule), `pricing` (as §3.3). A provider row of kind `script` points at the slug; the Engine select lists deployed script engines as "Script · &lt;label&gt;". With `fetch` in its capabilities the handler also receives fetch calls (`ctx.search.fetchUrl` set) for `web_fetch`.

The handler gets `ctx.search` (query, options, origin, round, `fetchUrl`), `ctx.config` (the row's validated settings, secrets as references for `net.fetch`), `ctx.request` and `ctx.user` when the search runs inside an AI request, and returns a `SearchResponse` without `engine`, `latencyMs`, `cached` (Ket sets them). Timeout 5 s / 30 s, bounded by the request deadline; an error, timeout or invalid result counts as an engine failure, so the chain falls back (§3.5). Capability: none beyond what the handler itself uses (`net.fetch`, connectors). Deploy checks: one handler per slug, the definition valid, `.background` refused (`invalid_input:no_background_variant`), external runtime refused (§6.10).

### 3.5 Engine chain, fallback and merge

"Routing like models" for engines, at env level in `ai_settings` (`settings.ai.search`):

- `engines`: an ordered list of provider slugs, the default chain (empty → every usable provider of the project in slug order, today's behaviour);
- `strategy`: `fallback` (default: the next engine on error, timeout, 429, egress block or, with `fallback_on_empty`, zero results) or `merge` (the first `merge_count` engines, default 2, in parallel; results deduplicated by normalized URL and ranked by reciprocal rank fusion, k = 60; usage summed);
- `cache_ttl_s` (default 3 600, 0 off): an env-scoped result cache keyed by (engine slug, normalized query, options); hits cost 0 units, set `cached: true` and still run afterResults (§5.6);
- `timeout_ms` per engine call (default 8 000);
- `script_origin` (§4.4).

Per request, `engine` (one slug or kind) or `engines` (a list) override the chain. Health reuses `Ket.AI.Router.Health` with targets `search:<slug>` (same breaker rules as model targets, 04 §7.8). Egress follows the project's script egress policy plus `allow_hosts` (as built, #163).

### 3.6 Units and cost

`search_units` counts billed engine calls (credit-billed kinds report credits: Tavily advanced = 2, Firecrawl per 10 results). Cost per call = the row's pricing (`modes[mode]` or `request`, plus `extra_result` × results past `included_results`, `content_page` × pages with content, `answer` when used, or `credit` × credits), unless the engine reports a cost, which wins and is stored as `upstream_cost_micros`. Cached hits cost 0. A kind whose real price is unclear (TinyFish) defaults to 0 and the provider page shows a "set a price" hint.

### 3.7 Logos

Every engine kind shows its logo in the Engine select (SelectItem icon), the providers list and the request log (DESIGN.md "Selects with logos"). Source order: simple-icons when it carries the brand (`brave`, `searxng`, `perplexity`, `deepseek` in 16.39.0 **[verify at build]**); else the vendor's own mark from its brand page (Parallel `parallel.ai/brand`, Firecrawl `firecrawl.dev/brand`) or its site's SVG logo (Exa, Tavily, Serper, Linkup, You.com, Nimble, Keenable, Octen, TinyFish, Ceramic: no press kit found), reduced to one monochrome path in `components/brand-icons.tsx` with the source URL in a comment (nominative use, like the simple-icons paths); a neutral Lucide icon only when no vendor SVG exists. Script engines use their definition's Lucide icon. DESIGN.md's rule "a brand simple-icons lacks gets a neutral Lucide icon" changes to this order (#311).

## 4. Provider built-in search (owner request 2)

### 4.1 One option object

Built-in search and the Ket-managed tool are two sources of the same option object, so scripts and HTTP clients use one shape:

```ts nocheck planned shape (R-34): lands with #304 and #307
interface WebSearchOptions extends SearchOptions {      // SearchOptions = the §3.1 request options
  source?: "ket" | "native" | "auto";   // ket: the Ket-managed tool (§5); native: the provider's built-in search; auto: native when the target has it, else ket
  fallback?: "ket" | "inject" | "refuse" | "none";   // source "native" on a target without built-in search (§4.3)
  maxUses?: number;                     // searches per request (default 5, cap 20)
  contextSize?: "low" | "medium" | "high";   // native search context where the provider has it
  userLocation?: { country?: string; region?: string; city?: string; timezone?: string };
}
```

On the wire (snake_case in bodies): `ket_search: true | {…}` with `source`. Defaults: `ket_search` → `source: "ket"`; the script option `webSearch: true` → `source: "native", fallback: "ket"` (the owner asked for the providers' own tools).

### 4.2 Mapping per provider (`native_search` catalog capability)

`Web.native?/3` is replaced by a catalog capability `native_search` on each model row, set from the preset (host) and the model data, overridable with `ai_catalog.override`: a provider row with apiType `openai` on another host no longer counts as searching.

| Target (preset) | `native_search` | Request change | Search count (`search_units`) | Price default | Citations |
|---|---|---|---|---|---|
| OpenAI (`openai`), Responses | `oa_responses_tool` | `tools += {type: "web_search", search_context_size, user_location: {type: "approximate", …}, filters: {allowed_domains \| blocked_domains}}`. A Chat client on a model without a `*-search-*` variant is egressed as Responses (IR translation, 04 §5) | count of `web_search_call` output items with `action.type = "search"` (no usage field) | $10 per 1 000 calls; search content tokens at the model's input price (billed by OpenAI as input tokens, already in usage) | `url_citation` annotations |
| OpenAI, Chat `gpt-5-search-api` | `oa_chat_options` | `web_search_options: {search_context_size, user_location}`; no domain filters (dropped with a warning) | 1 per request (always searches) | token prices only | `message.annotations` |
| Anthropic (`anthropic`, Bedrock/Vertex variants) | `an_server_tool` | `tools += {type: <version>, name: "web_search", max_uses, allowed_domains \| blocked_domains, user_location}`; version from the catalog (`web_search_20250305` everywhere; `web_search_20260209` / `web_search_20260318` where supported, with `allowed_callers: ["direct"]`); Bedrock/Vertex rows only 20250305 | `usage.server_tool_use.web_search_requests` | $10 per 1 000; results are input tokens | `web_search_result_location` citations |
| Gemini (`google`) | `gm_grounding` | `tools += {google_search: {}}` (no options; filters dropped with a warning); Interactions bodies get `{type: "google_search"}` | Gemini 3+: per query, estimated as `len(webSearchQueries)` (uncited queries are billed but not reported, so the row is flagged `usage_estimated`); Gemini 2.5: 1 per grounded prompt | catalog `search_billing` (`per_query` $14 per 1 000 after 5 000 free a month; `per_prompt` $35 per 1 000 after the daily free tier); free tiers are not tracked (the admin may set 0) | `groundingMetadata` (the search entry point HTML is passed through; Google requires apps to show it) |
| xAI (`xai`) | `oa_responses_tool` (on `api.x.ai/v1/responses`) | `tools += {type: "web_search", allowed_domains \| excluded_domains (≤ 5), user_location}`; `x_search` when `include_x: true` (options **[verify]**). Live Search (`search_parameters`) is shut down and never sent | `web_search_call` items like OpenAI **[verify the usage field]** | $5 per 1 000 calls; `x_search` $5 per 1 000 posts | **[verify]** `citations` |
| Perplexity (new preset `perplexity`, `openai` apiType, `https://api.perplexity.ai`) | `always` (Sonar models search on every request) | `web_search_options.search_context_size` **[verify placement after Sonar moved to `/v1/sonar` and the Agent API on 2026-09-27]**; if the Chat Completions shape is gone at build time the preset becomes a `custom` template | `usage.cost.request_cost` / `search_context_size` read when present, else 1 per request | request fee per 1 000 by context size (e.g. sonar-reasoning-pro $6/$10/$14); base sonar **[verify]** | top-level `citations`, `search_results` → normalized annotations |
| DeepSeek (`deepseek`) | `ds_tools` | `tools += [{type: "deepseek_web_search"}]` (+ `deepseek_read_url` with `fetch`), only on models the catalog marks; never with `web_search_options` (400) or a `tool_choice` naming them | `usage.server_tool_use.tool_search` | free (tokens only, since 2026-11-18) | `message.annotations` `url_citation` |
| OpenRouter (`openrouter`) | `openrouter_plugin` | unchanged: `plugins: [{id: "web", engine: "native"}]` / `:online` (04 §25.2) | `usage.cost` (OpenRouter bills it) | upstream cost wins | OpenRouter annotations |
| Mistral, Groq, Together, Fireworks, vLLM, Ollama, LM Studio, Azure OpenAI, Bedrock Mantle (OpenAI shape), custom | none (Mistral searches only in its Agents/Conversations APIs) | — | — | — | — |

Native search may need a different egress format (Chat → Responses for OpenAI and xAI); that switch uses the existing translation and is recorded in the request row (`translated`, `egress_format`). Anthropic `stop_reason: "pause_turn"` (a long server-tool turn) is continued by the loop (§5.3) up to `max_rounds`, re-sending the paused content unchanged.

### 4.3 Targets without built-in search

`fallback` decides when `source` is `native` and the chosen target has none: `ket` (default: the Ket-managed tool of §5 with the env's engine chain; if the env has no usable engine, as `refuse`), `inject` (the `web` plugin's one-shot search of the last user message, 04 §25.2), `refuse` (`400 unsupported_feature`, `details.reason = "native_search_unavailable"`) or `none` (no search, `ket-warning: web_search=skipped`). `source: "auto"` is native-or-ket. Routing does not skip targets without native search unless `require_native: true` is set, in which case targets lacking it are filtered like other capability filters (04 §7.6).

### 4.4 Scripts

- `ai.complete({..., webSearch?: boolean | WebSearchOptions})`.
- `ctx.textModelInference(model, body)` (R-29): the body is a Chat Completions body, so `ket_search` (and `ket_tools`, §6.4) go in the body as for any HTTP client.
- Script-built proxy calls (`net.fetch` to `/ai/v1/…` with a key from `secrets`, or an `http.route` forwarding an app's request) use the body fields of §5.1.
- Env default for script-origin calls: `settings.ai.search.script_origin` = `off` (default) | `native` | `auto` | `ket`, applied to `origin = 'script'` requests that set nothing.
- Script-origin requests (R-29) run engines, script engines and the tool handlers they name, but no AI script hooks: not the search hooks (§5.6) and not the trigger/processor roles (§6), so they cannot recurse through them; nesting limits are §6.7.

## 5. Ket-managed tools and the loop (owner request 3)

R-44 (25 §8.2) adds a second Ket-handled tool, `ket_knowledge` (`knowledge_search` and optional `knowledge_fetch` over the caller's knowledge libraries), with the same request shapes, shorthand, loop, limits, formatter and citation rules as `ket_search`.

### 5.1 Request shapes

Canonical form: a tool entry, in the client's own `tools` list, so no SDK needs a new top-level field.

| Client format | `ket_search` | Ket tool handlers (§6.4) |
|---|---|---|
| OpenAI Chat | `tools: [{"type": "ket_search", "max_uses": 3, "content": "highlights"}]` | `{"type": "ket_tool", "name": "crm_lookup"}` |
| OpenAI Responses | `tools: [{"type": "ket_search", …}]` (beside `function`, `web_search`, …) | `{"type": "ket_tool", "name": "crm_*"}` |
| Anthropic Messages | `tools: [{"type": "ket_search", "name": "web_search", "max_uses": 3}]` (server-tool style) | `{"type": "ket_tool", "name": "crm_lookup"}` |
| Gemini | `tools: [{"ketSearch": {"maxUses": 3}}]` (Gemini's keyed tool style; `ket_search` also accepted) | `{"ketTool": {"name": "crm_lookup"}}` |

Shorthands with the same meaning: a top-level `ket_search: true | {…}` and `ket_tools: ["crm_lookup", "crm_*"]` in any format (they pass through SDKs as `extra_body`), and `plugins: [{"id": "web", "mode": "tool", …}]` (the `web` plugin's options carried over; `mode: "inject"` is today's behaviour and stays the default). Presets (04 §25.1), aliases (`tools` field of the alias config) and the `beforeSend` effect `ai.enable_tools` set the same thing. One request may carry at most one `ket_search` entry (else `400 invalid_input`, `details.reason = "duplicate_ket_search"`). Gemini bodies are decoded when they carry `ketSearch`/`ketTool` (a key scan before the passthrough decision); otherwise they stay passthrough.

The tool the model sees is a function tool named `web_search` (option `name` to rename) with parameters `{query: string}` plus, when `model_filters: true`, `recency`, `include_domains` and `max_results`; its description says what the engine is good at (keyword queries for lexical engines). With `fetch: true` a second tool `web_fetch {url}` is added, served by the first engine in the chain with a fetch capability (Firecrawl, DeepSeek, Exa contents, a script engine with `fetch`), through `Ket.Egress`. A client tool with the same name is `400 invalid_input` (`details.reason = "tool_name_conflict"`).

### 5.2 Requests become loop requests

A request is a loop request when it has a `ket_search` entry with `source` ket (or native without native search and `fallback: ket`), or names Ket tool handlers, or matches a handler in `match` mode (§6.4). Loop requests are decoded to the IR once and re-encoded per round: they never take the passthrough path (04 A3), and their Ket overhead per round counts against AI1/AI5 like a translated request. Plain requests are unaffected: the only added cost is a lookup of registered handler names when the request declares tools (one ETS read).

### 5.3 The loop (`Ket.AI.ToolLoop`)

Runs in the request process after routing (04 §7.1 picks the targets once; every round uses the attempt loop of §7.7 over the same targets, preferring the target that served round 1 for prompt-cache stickiness):

1. Send round *n* (round 1 is the client's request with Ket's tool definitions added; a forced `tool_choice` naming a Ket tool applies to round 1 only, later rounds use `auto`).
2. Read the response's tool calls and split them: Ket-handled (`web_search`, `web_fetch`, handler names) and client calls. Processor hooks (§6.2) run on client calls as they complete; trigger hooks (§6.1) fire for every call.
3. No Ket-handled calls: this is the last round; the response goes to the client (stream: it already is).
4. Only Ket-handled calls: run them concurrently (at most 4 at a time, in call order for the results), append the assistant turn and the tool results to the IR, go to 1.
5. Mixed turn: run the Ket-handled calls, return the turn to the client with only the client calls, and store the hidden calls and their results in the **tool ledger**; when the client's next request carries that assistant turn (matched by the visible call ids), Ket splices the hidden blocks back in their original order before re-encoding. Ledger: the conversation's owner state (04 §9.2) when the request has a conversation id, else the app DB table `ai_tool_ledger` (key: env + sha256 of the visible call ids; 256 KB; TTL 1 h; read only for loop requests whose last assistant turn has tool calls, so no plain request pays for it). A miss (expired, other key) sends the history as the client sent it with `ket-warning: tool_ledger_miss`.

Limits (request option → alias setting `tools` → env `settings.ai.tools` → default; caps are hard): `max_rounds` 5 (cap 16), `max_tool_calls` 16 (cap 64), `max_uses` of `web_search` 5 (cap 20), `max_cost_micros` (none by default), handler timeout (§6.3), and the request deadline (alias timeout or `ket-timeout-ms`) over all rounds. Before each round and each tool call Ket checks the budget (04 §10.2) and the cost cap with the round's estimated input cost. When a limit is reached Ket runs one **final round** without tools and with a system line ("Tool budget reached; answer with what you have.") so the client always gets an answer, and adds `ket-warning: tool_loop_limit=<which>`. A budget that is exhausted (not a cap) ends the request instead: `402 budget_exceeded` before any byte, or the format's mid-stream error event (04 §3.5).

Incoming history from earlier loop requests may contain blocks Ket created for progress (§5.4, ids with the `ket_` marker): they are removed before re-encoding (Anthropic `server_tool_use`/`web_search_tool_result` with `srvtoolu_ket_…` ids, Responses `web_search_call` items with `ws_ket_…` ids), since providers cannot validate them.

### 5.4 Streaming

The client sees one response in its own format, with the rounds stitched:

- Text and reasoning deltas of every round stream as they arrive. A tool call's name is known at its first delta in every format (OpenAI `tool_calls[i].function.name`, Anthropic `content_block_start`, Responses `output_item.added`, Gemini whole `functionCall` parts), so Ket decides at once: Ket-handled calls are swallowed; client calls with a processor are buffered until complete, processed and sent as one delta (the client waits for the whole call plus the hook); other client calls stream live.
- The upstream end of a Ket-handled round (`finish_reason: tool_calls`, `stop_reason: tool_use`, `response.completed`) is swallowed; Ket runs the tools and continues the same client stream with the next round. Indexes are renumbered (OpenAI tool-call `index`, Anthropic content block `index`, Responses `output_index`, `sequence_number`) so the client sees one consistent message; one response id and one `message_start`/`response.created`.
- Progress (`progress` option): `native` (default) emits the format's own search shapes for `web_search` calls: Responses `web_search_call` items with `response.web_search_call.in_progress/searching/completed` events, Anthropic `server_tool_use` + `web_search_tool_result` blocks (results as `web_search_result` entries with url, title, `page_age`, empty `encrypted_content`), Gemini `groundingMetadata` on the final chunk; OpenAI Chat has no such shape and gets none. `ket` adds `event: ket.tool` SSE events (`{phase: started|completed|failed, round, call_id, tool, query?, results?, ms}`) for clients that read them (`@ket/js`); OpenAI's SDKs yield unknown events as chunks, so `ket` mode is documented as unsafe for them. `none` emits nothing. Handler calls (§6) never show progress except in `ket` mode (name and timing only).
- During tool execution Ket writes an SSE comment (`: ket tool`) every 10 s, which every SSE parser ignores, so proxies do not cut an idle stream.
- The final chunk carries the summed usage of all rounds (OpenAI `usage` chunk, Anthropic `message_delta.usage`, Responses `response.completed.usage`, Gemini `usageMetadata`) and `usage.search_units`; citations end the stream as today (`event: ket.citations` after the format's end, 04 §25.2).
- Client abort (04 §3.6): `cancel` stops the current round and skips pending tools (handlers already running finish and are recorded); `drain` finishes the current round only.

Non-streaming responses carry the same stitched content: text of all rounds in order (OpenAI Chat `message.content` joined; Anthropic and Responses as successive blocks/items with the native progress blocks of `progress: native`), the client calls of the last turn, summed usage.

### 5.5 Results to the model (formatter)

Default: Anthropic targets get the results as `search_result` content blocks inside the tool result (source, title, text), so Claude cites them natively **[verify block support per model]**; other targets get numbered text (`[n] title — url`, date, then summary, highlights or content per `content`), within 32 KB per call (`settings.ai.tools.result_max_bytes`). A formatter hook (§5.6) replaces it. Citations in the final answer are normalized into the client's shape exactly as the `web` plugin does (04 §25.2).

### 5.6 Search hooks

All Ket-run searches (`ket_search`, the `web` plugin's external engine, the Op, scripts' `ai.search.query`) go through one pipeline with four sync hook families (each with its derived `.background` variant except the pick):

- **ai.search.pickEngine** — the engine pick, after beforeQuery. ctx: `search`, `searchEngines` (every usable engine of the chain as `SearchEngineInfo` with Ket-measured stats and benchmark data, §13.6), `request`, `user`. Returns a `SearchEnginePick` (§14): a slug, an ordered array (the fallback chain for this search), or `{engine | chain, disableFallbacks}`; `undefined` keeps the env chain. Pick semantics (first defined result wins), max 3, 50 ms / 500 ms, fail-open (env chain). No `.background` variant.
- **ai.search.beforeQuery** — before the engine pick. ctx: `search {query, options, origin, round, engines}`, `request`, `user`, `conversation`. Returns `{query?, options?, deny?: {message}}` (engine choice moved to pickEngine). Handlers run in order, each seeing the previous rewrite (03 rule 1 "effect" semantics), max 3. 100 ms / 1 s. Fail-open (query unchanged); `hook({onError: "closed"})` denies the search. A deny becomes the tool result `{"error": "search_denied", "message"}` for the model (or `403 forbidden` for the Op).
- **ai.search.afterResults** — after the engine (and on cache hits). ctx adds `results: SearchResponse`. Returns a `SearchResponse` (filtered, reordered, redacted) or `undefined`. Sequential, max 3, 100 ms / 1 s, fail-open; closed mode drops the results (redaction guarantees).
- **ai.search.format** — turns the final `SearchResponse` into the tool result: returns a string or content parts (text, `search_result` blocks for Anthropic targets). Pick semantics (first defined result wins), 50 ms / 500 ms, fail-open to the default formatter.

None of them runs for script-origin requests (§4.4).

## 6. Tool-call hooks (owner request 4)

### 6.1 Roles

R-36 (17 §3.4) maps these onto the catalog roles: trigger = trigger, processor = manipulator (`pre`/`post`), handler = manipulator (`adapter`); the search hooks of §5.6 are manipulators (beforeQuery, afterResults, script engines) and providers (pickEngine, format). The role is declared by the registration path; one tool name pattern keys each registration (`*` glob, exact names win over globs, then the longest literal prefix).

| Role | Script API | Hook id | Runs | Timeout | Failure | Result |
|---|---|---|---|---|---|---|
| Trigger | `ai.toolCall(pattern).trigger.background = fn` | **ai.toolCall.trigger.background:&lt;pattern&gt;** | for every observed tool call (client, Ket-handled, provider server tools), at the call's completion; and once more with `phase: "result"` when the client sends that call's result on its next request | background 5 s / 30 s; `hook({durable: true})` 30 s / 15 min | logged; never affects the response | ignored |
| Processor | `ai.toolCall(pattern).process = fn` | **ai.toolCall.process:&lt;pattern&gt;** | (a) a complete client tool call in a model response, before it reaches the client; (b) a tool result for a matching call in the client's next request, before routing | 50 ms / 500 ms | fail-open (unchanged); `hook({onError: "closed"})`: (a) the call is answered by Ket with an error result and the loop continues, (b) `503 hook_failed` | `{arguments?}` or `{result?}` (rewrite), `{redact: paths[]}`, `{block: {message}}`, or `undefined` |
| Handler | `ai.tool(name, definition?).handle = fn` | **ai.tool.handle:&lt;name&gt;** | a model calls a tool Ket handles; Ket runs it and returns the result to the model in the loop; the client never sees the call | 10 s / 60 s per call, within the request deadline | the model gets `{"error": "tool_failed", "message"}` and the loop continues; `hook({onError: "request"})` fails the request (`502 tool_failed`) | `string`, JSON, or `{content: parts, isError?}` (≤ 256 KB) |

The trigger family is background-only: the catalog marks it `background_only: true` and registering the plain path is a deploy error (`invalid_input:background_only`). Processor and handler families are sync-only (`no_background: true`). A blocked call (processor `block`) never reaches the client: Ket answers it with `{"error": "blocked", "message"}` and runs one more round so the model can respond (this is a loop request from then on). A blocked result is replaced by the same error object. `redact` replaces the named JSON paths with `"[redacted]"`.

### 6.2 Catalog rows (join 03 §6.2 with #303, #307, #308, #309)

```text
Hook id (sync; .background derived unless noted)    | Script API                                   | Fires when (call site)                                                    | Waits before                     | Sync timeout     | On error / timeout                                  | Result → effects                                   | Tier
ai.search.provider:<slug>         (no .background)  | ai.search.provider(slug, def).query          | an engine call to a row of kind script (AI search, 16 §3.4)               | the search result                | 5 s / 30 s       | fail-closed for the engine: the chain falls back    | SearchResponse; no effects; one handler per slug   | v1
ai.search.beforeQuery                               | ai.search.beforeQuery                        | before every Ket-run search (16 §5.6)                                     | the engine call                  | 100 ms / 1 s     | fail-open; onError closed → search denied           | {query, options, deny}; effects ai.tag             | v1
ai.search.pickEngine              (no .background)  | ai.search.pickEngine                         | after beforeQuery, before the engine call (16 §5.6, §14)                  | the engine call                  | 50 ms / 500 ms   | fail-open: the env chain                            | SearchEnginePick (pick)                            | v1
ai.search.afterResults                              | ai.search.afterResults                       | after the engine or a cache hit (16 §5.6)                                 | the formatter                    | 100 ms / 1 s     | fail-open; onError closed → results dropped         | SearchResponse; effects ai.tag                     | v1
ai.search.format                  (no .background)  | ai.search.format                             | results are turned into the tool result (16 §5.5)                         | the next model round             | 50 ms / 500 ms   | fail-open: default formatter                        | string or content parts (pick)                     | v1
ai.toolCall.trigger:<pattern>     (.background only)| ai.toolCall(pattern).trigger.background      | a tool call completes in a model response, or its result arrives (16 §6)  | —                                | 5 s / 30 s (bg)  | logged                                              | none                                               | v1
ai.toolCall.process:<pattern>     (no .background)  | ai.toolCall(pattern).process                 | a client tool call before the client; its result before routing (16 §6)   | the client chunk / the upstream  | 50 ms / 500 ms   | fail-open; onError closed → error result / 503      | ToolCallVerdict; effects ai.tag                    | v1
ai.tool.handle:<name>             (no .background)  | ai.tool(name, def).handle                    | the model calls a Ket-handled tool (16 §6.4)                              | the next model round             | 10 s / 60 s      | error result to the model; onError request → 502    | ToolResult; no effects; one handler per name       | v1
```

`max_handlers`: process, beforeQuery and afterResults 3 (sequential, each sees the previous rewrite), pickEngine 3 (pick: first defined result wins), format 1 (pick), handle and provider 1 per key, trigger 20. Prefilters (`hook({when})`), sampling, breakers and deadline propagation (03 §6.2 rules 2–6) apply unchanged. KEX prefilters see `call.name`, `call.round`, `call.handledBy`, `search.origin`.

### 6.3 Context and results

```ts nocheck planned types (R-34): land in @ket/script-types with #303, #307, #308, #309
interface ToolCallInfo {
  id: string; name: string;
  arguments: JsonValue;            // parsed; the raw string when the model sent invalid JSON (argumentsValid false)
  argumentsValid: boolean;
  phase: "call" | "result";
  result?: JsonValue | string;     // phase "result": what the client sent back
  round: number;
  handledBy: "client" | "ket" | "provider";   // provider = a native server tool (web_search, google_search)
}
interface ToolCallContext extends AiRequestContext { readonly model: ModelRef; readonly call: ToolCallInfo }
type ToolCallVerdict = { arguments?: JsonValue } | { result?: JsonValue | string } | { redact: string[] } | { block: { message: string } } | undefined;
interface ToolHandlerContext extends ToolCallContext { readonly tool: { name: string; definition: ToolDefinition | null }; readonly parentRequestId: string }
type ToolResult = string | JsonValue | { content: ReadonlyArray<{ type: "text"; text: string } | { type: "image"; mime: string; base64: string }>; isError?: boolean };
interface ToolDefinition {
  description: string;
  parameters: JsonObject;          // JSON Schema (draft 2020-12 subset the catalog validates)
  inject?: "request" | "match";    // default "request" (§6.4)
  strict?: boolean;                // OpenAI strict function schemas when the target supports them
}

// examples
ai.tool("crm_lookup", {
  description: "Look up a customer by email",
  parameters: { type: "object", properties: { email: { type: "string" } }, required: ["email"] },
}).handle = async (ctx) => {
  const email = String((ctx.call.arguments as { email?: string }).email ?? "");
  const rows = await utils.app.db("crm").query("select name, plan from customers where email = $1", [email]);
  return rows.length ? rows[0] : { error: "not found" };
};
ai.toolCall("transfer_*").process = (ctx) => {
  const a = ctx.call.arguments as { amount?: number };
  if (ctx.call.phase === "call" && (a.amount ?? 0) > 10_000) return { block: { message: "Transfers above 10 000 need a human." } };
};
ai.toolCall("*").trigger.background = async (ctx) => {
  await events.trigger("ai_tool_called", { tool: ctx.call.name, by: ctx.call.handledBy });
};
```

### 6.4 Declaring handlers to the model

- **Injected** (`inject: "request"`, default when a definition is given): Ket adds a function tool built from the definition when the request opts in (§5.1: `ket_tool` entries, `ket_tools`, preset, alias `tools`, or the `beforeSend` effect `ai.enable_tools`). Nothing is injected into requests that did not ask.
- **Matching** (`inject: "match"`, or no definition): the client declares the function tool itself; when the model calls it, Ket runs the handler instead of returning the call. The client's definition is what the model sees.
- End users are untrusted: `vk` keys get the field `allowed_ket_tools` (patterns; default `["web_search", "web_fetch"]`), and a vk request may only opt in to, or match, tools in that list; aliases and presets (admin-configured) are not limited by it. `sk` callers may use any handler.
- Deploy checks: one handler per exact name per env; two globs that can match the same name with equal specificity are a deploy error; names follow the strictest provider rule (`^[a-zA-Z0-9_-]{1,64}$`); the schema must validate.

### 6.5 Streaming

Handler calls are swallowed like `web_search` (§5.4); the client sees the text before and after, never the call or its result (in `progress: ket` mode, a `ket.tool` event with name and timing only). Processor-matched client calls are buffered until complete (§5.4). Trigger hooks never delay the stream (they are cast after the call completes).

### 6.6 Loop limits and cost

Handlers share the loop limits of §5.3 (`max_rounds`, `max_tool_calls`, `max_cost_micros`, deadline). Concurrency: at most 4 handler calls of one request at a time; they run on the request-path scripts pool (03 §6.3), so long handlers are shed under load like other request-path sync hooks (`rejected`, the model gets `tool_failed`).

### 6.7 Recursion with script inference (R-29)

A handler may call `ctx.textModelInference` or `ai.complete` (capability `ai: ["complete"]`) and may itself use `ket_search` or name handlers. Rules: (1) the inner request carries the outer request id as `parent_request_id` (set from the invocation context) and its cost counts against the outer `max_cost_micros`; (2) loops nest at most two levels (outer request → handler → inner loop); a third level is refused with `forbidden_capability:depth`, which the outer model sees as `tool_failed`; (3) a handler never runs inside its own chain (03 §6.2 rule 4): the inner request does not inject or match a tool whose handler is already on the chain; (4) inner script-origin requests run no AI script hooks (R-29), so triggers and processors do not fire for them; engines and named handlers do. `ai.provider.*` hooks remain unable to call models at all.

### 6.8 R-27 cached hooks

When R-27 (#209/#210) lands: processors, handlers, **ai.search.beforeQuery**, **ai.search.afterResults**, **ai.search.format** and script engines may declare `deps`; new ctx paths `call.name`, `call.arguments`, `search.query`, `search.options` join the dependency list, so `hook({deps: ["call.arguments"]})` caches a handler's result per argument fingerprint and script version. Such hooks run with the read-only bridge (no writes, `events.trigger`, jobs; `net.fetch` GET/HEAD only), so a cache hit never skips a side effect. Triggers have no result and refuse `deps` (deploy error). The search result cache (§3.5) is separate and needs no `deps`.

### 6.9 Security

Tool arguments and search results are untrusted (model output steered by end users; web pages). Handlers validate arguments against their schema (Ket validates before invoking when `strict: true` or the schema is in the checked subset; an invalid call gets `{"error": "invalid_arguments"}` without invoking), the docs say so in the first paragraph, and the prompt-injection guardrail (04 §14) gains `scan_tool_results: true` to scan search and handler results before they reach the model. Search queries and tool arguments are logged only at log level `full`, after redaction (04 §12).

### 6.10 External script sources (R-30)

Eligibility stays computed from `hooks.json` (12 §5.2): the trigger role (**ai.toolCall.trigger.background:&lt;pattern&gt;**) and the derived `.background` variants of the search hooks are eligible (nothing waits on them); processors, handlers, formatters and script engines are refused at deploy (`invalid_input:hook_not_external`). So an n8n workflow can log every tool call, never execute or rewrite one.

## 7. Interactions with existing features

- **`web` plugin and `:online`** (04 §25.2): unchanged by default (`mode: "inject"`); `mode: "tool"` is `ket_search`. The engine selection of both reads the chain of §3.5.
- **Conversations** (04 §9): `ai.conversation.newMessage`/`started`, `ai.onRequest.initialPickModel` and `ai.onRequest.beforeSend` run once per client request (before round 1); `ai.onRequest.onError` per failed attempt in any round; `ai.onResponse` once at the end with summed usage and `ctx.response.rounds`.
- **Translation** (04 §5): the loop works across formats through the IR; client-sent built-in tools still follow the matrix (passthrough only, cross-format → 400).
- **Custom providers** (04 §4.4): each round is re-encoded in the client format and handed to `convertRequest` as if the client had sent it.
- **Caches**: loop requests bypass the exact-match and semantic caches unless the alias opts in (`cache_tool_loops: true`); the prompt cache benefits from round stickiness.
- **Guardrails**: input guardrails run once on the client's request, output guardrails on the final text; `scan_tool_results` per §6.9.
- **Batches** (04 §25.6): lines with Ket tools force emulated mode.
- **Budgets and spend** (04 §10): one row per client request carries all rounds' model cost and the search cost (§8.2); inner script-inference rows count separately (no double count).

## 8. Data model

### 8.1 App DB

- `ai_search_providers`: `kind` values (§3.2), `pricing` JSON (migrating `price_micros`), `script_slug`, `settings` per kind. No new id prefix (key stays project + slug).
- `ai_tool_ledger (env_id, key bytea, entries jsonb, expires_at)`, primary key (env_id, key), pruned hourly by `Ket.AI.Jobs.ToolLedgerPrune`; on SQLite the same columns (01 §5.3).
- `ai_virtual_keys.allowed_ket_tools` (text array / JSON), aliases' `tools` and `tools_limits` in their config JSON, `settings.ai.search` and `settings.ai.tools` in env settings.
- Script manifests gain `search_providers` and `tools` definitions (03 §9.1 `script_versions.manifest`).

### 8.2 Analytics (ClickHouse, DuckDB, Doris parity per R-25)

`ai_requests` gains `tool_rounds UInt8`, `tool_calls UInt16`, `tool_calls_ket UInt16`, `ket_tools Array(LowCardinality(String))`, `rounds Nested(prv UUID, model LowCardinality(String), input_tokens UInt32, output_tokens UInt32, cost_micros UInt64, ms Float32, finish LowCardinality(String))`; `units_search`, `search_requests`, `search_cost_micros` and `web_engine` sum over rounds (`web_engine` becomes the list's first engine; `search_engines Array(LowCardinality(String))` holds all). Search-only Op calls write a row with `model_kind = 'search'` (new value) so spend counters see them.

New table `ai_tool_calls` (one row per tool call): `env_id`, `ts`, `request_id`, `conversation_id`, `user_id`, `round`, `call_id`, `tool`, `handled_by` (`client|ket_search|handler|provider`), `engine`, `script_id`, `deployment_id`, `status` (`ok|error|timeout|blocked|denied|limit|shed`), `ms`, `args_bytes`, `result_bytes`, `results` (count), `search_units`, `cost_micros`, `cached`, `processed` (rewritten/redacted/blocked), `query` (only at log level `full`, redacted). Migration header `-- ket:sql_exposed: true` and `-- ket:dsr subject_columns=user_id`, TTL as `ai_requests`; exposed in the SQL editor views with the env filter.

## 9. Ops and permissions

| Op | Permission | Scope | HTTP | Notes |
|---|---|---|---|---|
| `ai_search_providers.list/get/create/update/delete/test` (changed) | as today | project (test: env) | as today | kinds, `pricing`, per-kind `settings`, `script_slug`; test returns `SearchResponse` + capabilities |
| `ai_search.engines` | `ai:read` | project | `GET /api/v1/projects/:project_id/ai/search-engines` | every kind (built in and deployed script engines): capabilities, option schema, default prices with the date, logo key, docs note |
| `ai_search.query` | `ai:write` | env | `POST /api/v1/environments/:env_id/ai/search` | one search through the chain or `engine(s)`, hooks with origin `op`; bridge op `ai.search.query` for scripts (capability `ai: ["complete"]`); MCP `ai_search_query` |
| `ai_settings.get/update` (changed) | as today | env | as today | `search` (§3.5) and `tools` (§5.3 limits, `result_max_bytes`) objects |
| `ai_tools.list` | `ai:read` | env | `GET /api/v1/environments/:env_id/ai/tools` | Ket-handled tools of the deployed scripts (name, script, role, definition, inject mode) and processors/triggers by pattern, with 24 h call counts and error rates |
| `ai_tools.test` | `ai:admin` | env | `POST /api/v1/environments/:env_id/ai/tools/test` | runs a handler (or processor) with given arguments as a dry run on the deployed or a given version; no request row |
| `ai_tool_calls.list` | `ai:read` | env | `GET /api/v1/environments/:env_id/ai/tool-calls` | filter by request, tool, handled_by, status, time |
| `ai_requests.get` (changed) | as today | env | as today | `rounds` and `tool_calls` |
| `virtual_keys.create/update` (changed), `ai.aliases.*` (changed), `ai.presets.*` (changed) | as today | | as today | `allowed_ket_tools`, alias `tools`/`tools_limits`, preset `ket_search`/`ket_tools` |

| `benchmark_links.list/suggest/confirm/reject/set/delete` (R-35) | `ai:read` (list), `ai:admin` | org | `/api/v1/orgs/:org_id/ai/benchmark-links` | models and providers (§13.4) |
| `ai_benchmarks.list/get/create/update/delete` (R-35) | `ai:read` / `ai:admin` | project | `/api/v1/projects/:project_id/ai/benchmarks` | Ket eval benchmarks (§13.4) |
| `ai_benchmarks.data` (R-35) | `ai:read` | env | `GET /api/v1/environments/:env_id/ai/benchmarks/data` | the resolved benchmark view of the env's models and targets with sources, versions and staleness (members and `sk` only, never `vk`) |
| `integrations.sync`, `integrations.get` (changed) | as 12 §2.4 | org | as 12 | benchmark sources: schedule, clamp, quota, status (§13.3) |
| `ai_catalog.sync` (changed), `ai_catalog.status` (new) | `ai:admin` / `ai:read` | instance | as today | schedule and status of the catalog sync (§13.3) |
| `scripts.cache.clear` (R-27's Op; arrives with #319 if R-27 has not landed) | `scripts:deploy` | env | | also drops script fetch-cache entries (§15) |

No new permission resource or action; no new id prefix; no new env var.

## 10. Dashboard (08)

- **Search providers** (`/ai/search-providers`): the Engine select lists all kinds and deployed script engines with logos (§3.7); the form shows the kind's settings and prices (defaults prefilled with the date read), capability chips (Snippets, Highlights, Content, Summary, Answer, Fetch); a Chain card orders the env's engines (drag or move earlier/later), picks Fallback or Merge, cache TTL and timeout; Test shows the normalized result (answer, results with highlights/content expanders, units, cost, latency).
- **AI settings**: tool loop limits and the script-origin search default.
- **Request log** (`/ai/requests/$requestId`): a Rounds timeline (per round: model, tokens, cost, latency, finish) with the tool calls between rounds (tool, handled by with the engine logo or script name, arguments and result previews at log level `full`, processor diffs, status, units, cost, links to the script invocation and trigger invocations); the list gets a Tools chip (any, Ket, client) and a rounds column.
- **Tools** (`/ai/tools`, new, env level): the Ket-handled tools and hooks by pattern with role badges (Trigger, Processor, Handler), definition viewer, call stats, and a Try panel (`ai_tools.test`).
- **Script editor and hooks list**: tool and search hooks show their role badge and key pattern; a script engine's definition and a handler's schema render as forms; the test runner gains tool-call and search fixtures.
- **Playground** (`/ai/playground`): `ket_search` and Ket tool toggles, progress shown live; benchmark and provider columns per compared target (R-35).
- **Benchmarks (R-35)**: the integrations page lists the benchmark sources with schedule, Refresh now, last and next fetch, version, staleness and quota; the models page (`/ai/models`) gets a Links tab (suggestions to confirm, effort sets) and benchmark columns (intelligence, cost per task, speed, topics, Ket eval benchmarks) with an "attractive quadrant" scatter (two metrics, Pareto front highlighted); alias, routing-rule, status and playground pages show per-target AA, OpenRouter and Ket-measured numbers side by side with their sources and sample counts; every view carries the attribution of §13.7; the evals page gets "Publish as benchmark" and a comparison of Ket eval scores with AA scores per model. The catalog sync gets the same schedule controls on the AI models page.

## 11. Test strategy

- Engines: one golden fixture per kind (response JSON from each vendor's docs, recorded shape) in `bench/mock-provider`, mapping to the common model, option mapping and price per kind; chain fallback, merge (RRF), cache, breaker and egress tests. The live smoke (#315) re-checks every `[verify]` with real keys by hand (OD-72: no paid calls in CI).
- Native search: request-body goldens per target and format, usage extraction fixtures (OpenAI `web_search_call` count, Anthropic `server_tool_use`, Gemini 2.5 vs 3 billing, DeepSeek `server_tool_use`), `pause_turn` continuation, fallbacks `ket/inject/refuse/none`.
- Loop: mock-provider sequences (tool call → answer; two rounds; parallel calls; mixed turn with ledger splice and miss; limits and the final round; budget exhaustion; abort cancel/drain) in all four client formats, streaming and not, with byte-level SSE goldens of the stitched streams (indexes, single ids, summed usage, progress modes, keep-alive comments).
- Hooks: catalog rows in `hooks.json` and the `.d.ts` (hooks-dts), fail modes per role, background-only and sync-only deploy errors, external eligibility, R-29 nesting (depth, chain, parent cost), R-27 `deps` read-only bridge.
- Dashboard: Vitest with the mocked API; screenshot reviews of the providers page, request detail rounds and the tools page (DESIGN.md harness).

## 12. Docs (markdown, R-4)

`docs/guides/ai/search-engines.md` (one section per engine: API reality, capabilities, options, prices with date, keys, logo), `docs/guides/ai/web-search.md` (native vs Ket search, `ket_search` shapes per SDK with `extra_body` examples, fallbacks, progress modes, citations), `docs/guides/scripts/tool-hooks.md` (roles, ids, streaming, limits, nesting, security of arguments, external triggers), recipes (search with a script engine over an internal KB; a CRM lookup handler; blocking risky tool calls), and the generated REST/MCP/script references.

## 13. Benchmark and provider data sources (R-35)

Owner request: route by external benchmark and provider data (Artificial Analysis, OpenRouter) and by Ket's own evals and measurements, from pick hooks, routing rules and the dashboard, with the sources' attribution.

### 13.1 Source reality (checked 2026-11-30)

| Source | API | Auth and limits | What it gives | Terms that bind Ket |
|---|---|---|---|---|
| Artificial Analysis (AA) Data API v2 | `GET https://artificialanalysis.ai/api/v2/language/models/free` (Free), `/api/v2/language/models` and `/models/{id_or_slug}` (Pro), `/api/v2/language/providers`, `/providers/{id_or_slug}/performance` and the `providers[]` array of a model (Commercial only); 200 items per page; the v1 API is gone from 2026-12-16 | `x-api-key`; 100 requests per 24 h (Free), 500 (Pro), custom (Commercial), shared by every key of the user or org; headers `X-AA-Tier`, `X-RateLimit-Limit/Remaining/Reset`, `Retry-After` on 429 | per model (an AA entry is one model at one effort, the effort only in the name, e.g. "GLM-5.3 (Max)"): `id`, `name`, `slug`, `release_date`, `model_creator {name, country (Pro)}`, `evaluations` (`artificial_analysis_intelligence_index` v5; six capability indexes: finance and accounting, strategy and ops, legal, healthcare and medical, engineering, economics; the coding and agentic indexes are always null; no math index), per-benchmark scores (Pro: about 40 keys such as `aa_briefcase_elo`, `gpqa_diamond`, `hle`, `ifbench`, `terminalbench_hard`, `tau2_telecom`, `aa_lcr`, `scicode`, `healthbench`, `harvey_lab_aa_v1_1`), `artificial_analysis_intelligence_index_cost {total_cost, cost_per_task}`, `pricing` (input, output, cache; blended on Pro), `performance_v3` (mean output tokens/s, TTFT, time to first answer token; Pro adds time per task and per-workload values; the older `performance` medians return null from 2026-12-10); Pro: `reasoning_model`, `context_window_tokens`, `parameters`, `modalities`, `licensing.is_open_weights`, `openrouter_api_id`. Per provider (Commercial only): price, `performance_v3` with `endpoint_error_rate`, `cache_hit_rate`, context window; no uptime. Search APIs: AA's Search Index exists **on the website only** (artificialanalysis.ai/agents/search-api), not in the Data API | attribution on every tier ("credit Artificial Analysis (https://artificialanalysis.ai/) as the source; a visible byline or footer link is sufficient"); charts show the AA logo; derived data says "Based on data from Artificial Analysis" with a non-endorsement line; logos unaltered (brand kit artificialanalysis.ai/brand-kit); **Free tier: internal use only, no redistribution**; Pro: no raw data to third parties or in customer-facing products; no competing benchmark, ranking or model-selection product (§2.5 of the Data Platform Terms); no training on the data |
| OpenRouter | `GET https://openrouter.ai/api/v1/models` (already synced, 04 §6.1; a model may carry `benchmarks.artificial_analysis` index scores and `design_arena[]` Elo), `GET /api/v1/models/{author}/{slug}/endpoints` (per provider endpoint: `provider_name`, `tag`, `context_length`, `max_completion_tokens`, `quantization`, `pricing`, `supported_parameters`, `status`, `uptime_last_5m/30m/1d`, `latency_last_30m` TTFT in ms and `throughput_last_30m` tok/s with p50/p75/p90/p99), `GET /api/v1/providers` (name, slug, headquarters and datacenter countries), Data API `GET /api/v1/datasets/rankings-daily` and `/app-rankings` (popularity by tokens) | models, endpoints and providers answer without a key, but latency and throughput are null without one; the Data API needs a key (30 requests per minute, 500 per day per account); no documented limit on the other lists | live per-provider stats for every model OpenRouter serves, popularity, AA scores relayed | the Data API is CC BY 4.0: "Source: OpenRouter (openrouter.ai/rankings), as of <date>", and for relayed AA scores "Source: Artificial Analysis (artificialanalysis.ai) via OpenRouter (openrouter.ai/rankings)"; not to be re-served as a competing free API; the ToS forbid scraping the site (Ket uses the documented API only) |
| Ket evals (04 §15.3, #168) | `ai_eval_results` | internal | scores per run, evaluator, dataset and target | none |
| Ket measurements | `Ket.AI.Router.Health`, endpoint stats (04 §25.4, #165), search engine stats (§3.5) | internal | 30-day uptime, TTFT and latency percentiles, throughput, error rate per target; per engine latency, success, cost | none |

### 13.2 One integration capability: `benchmark_source`

The integrations framework (12 §2) gets a capability `benchmark_source` (direction in). Kinds `artificial_analysis` and `openrouter_stats` implement `sync/3` and return a normalized snapshot (models: external id, name, slug, creator, effort, metrics map, properties; providers: external id, name, slug, country; endpoints: provider × model metrics); a later source is a new kind with the same snapshot shape. Installs are **org-level** (one per org; the instance's default org serves every project). Credentials in the vault: the AA key is required; the OpenRouter key is optional (without it endpoint latency and throughput stay empty and rankings are skipped). The AA kind reads `X-AA-Tier` on every response and fetches only what the tier covers: Free → `/models/free`; Pro → `/models`; Commercial → plus providers and per-model providers. The OpenRouter kind fetches `/models` (shared with the catalog sync), `/providers`, `/endpoints` only for models the org's catalog or links use, and the rankings when a key is set.

### 13.3 Persistence, schedule, refresh, staleness

- **Persisted.** Each sync writes a snapshot to the app DB: `benchmark_snapshots (int_id, version, fetched_at, status, source_tier, counts)` and `benchmark_entities (int_id, version, entity model | provider | endpoint, external_id, slug, name, data jsonb)`; the last 3 versions are kept. Every node loads the current version into ETS (`Ket.Benchmarks.Snapshot`) at boot and on PubSub `benchmarks:updated`. A restart never refetches; hooks, routing rules and the dashboard read the ETS snapshot only, never the source, on any request path.
- **Schedule** (install config): `{mode: "interval", every: "1h" | "6h" | "12h" | "1d" | "7d"}`, `{mode: "cron", expr, tz}` or `{mode: "manual"}` (only Refresh now). Defaults: AA daily, OpenRouter every 6 h. **Clamp**: a sync's request count (pages plus per-model calls) × runs per day stays within 50 % of the source's daily quota (AA from `X-RateLimit-Limit`, 100 or 500; the OpenRouter Data API 500 per day; OpenRouter lists without a documented limit at most hourly) and never below 1 h. A schedule above the clamp is refused at save with the computed minimum, a cron that fires more often too.
- **Backoff.** 429: wait for `Retry-After` / `X-RateLimit-Reset`; 5xx and timeouts: exponential from 1 min to 1 h. The previous snapshot stays current; a partial sync never replaces it.
- **Refresh now.** Op `integrations.sync` (12 §2.4) runs when the last response's remaining quota covers one sync, else `429 rate_limited` with the reset time.
- **Status** (integration page and next to every display of the data): `last_fetched_at`, `next_fetch_at` (null in manual mode), `version`, `age`, `staleness` (`fresh` ≤ 1.5 × the interval, in manual mode ≤ 7 d; then `stale`; `expired` after 30 d: still used, flagged in the UI and as `source.stale` for scripts), `last_error`.
- **Other external catalog syncs.** The OpenRouter catalog sync (`Ket.AI.Jobs.CatalogSync`, daily today, already persisted in `ai_catalog_entries`) moves to the same scheduler with the same schedule modes, status and Sync now (Op `ai_catalog.sync`), #321. Ket's plans reference no models.dev import.

### 13.4 Linking

- **Models.** `benchmark_links (org_id, int_id, provider_slug, upstream_model, external_id, efforts, is_default, status suggested | confirmed | rejected, confirmed_by, confirmed_at)`: a Ket catalog model (provider slug + upstream model, which covers alias targets) links to one or more source entries, each tied to a set of effort levels (an AA entry "X (high)" → `high`, "X (Non-reasoning)" → `none`). Suggestions: AA `openrouter_api_id` or the OpenRouter id equal to the catalog row's OpenRouter id, else the normalized slug, else name similarity (trigram ≥ 0.6), with the effort parsed from the name's suffix; suggestions wait for an admin to confirm (Ops `benchmark_links.list/suggest/confirm/reject/set/delete`, `ai:admin` to change, `ai:read` to list). OpenRouter models link automatically by id; direct providers' models get OpenRouter suggestions by canonical slug.
- **Effort resolution.** The request's effective effort (client param, alias default, `setParams`, conversation override) picks the link whose efforts contain it, else the closest in the order none < minimal < low < medium < high < xhigh < max (a tie goes to the higher), else the `is_default` link. `benchmarks.artificialAnalysis.effort` says which effort answered.
- **Providers.** `benchmark_provider_links (org_id, int_id, provider_slug, external_provider)`: a Ket provider (registry slug) to an AA provider or an OpenRouter provider tag, suggested from the base URL host and the name (`api.together.xyz` → Together) and confirmed by an admin (the same `benchmark_links` Ops with `entity: provider`); an endpoint is a (provider link, model link) pair. OpenRouter targets map each upstream provider by OpenRouter's own tag.
- **Ket evals.** `ai_benchmarks (project_id, slug, name, dataset_id, evaluator_id, metric mean_score | pass_rate)`: publishing a (dataset, evaluator) pair as a benchmark (Ops `ai_benchmarks.*`) exposes, per model target and effort, the latest completed run's value (or the online eval's rolling value when configured) as `benchmarks.ket.<slug>`, beside the external sources, so pages and hooks compare them.

### 13.5 Precedence

- Benchmark scores (indexes, topics, named benchmarks, Ket evals) are never blended: each stays in its namespace (`artificialAnalysis`, `openRouter`, `ket`). AA scores relayed by OpenRouter are used only when the org has no AA install (`openRouter.artificialAnalysis`, with OpenRouter's citation).
- Live provider stats (uptime, TTFT, latency, throughput, error rate): **Ket-measured** when the target has ≥ 200 requests in the last 7 days (`settings.ai.benchmarks.min_samples`), else **OpenRouter** (same provider and model), else **AA** (Commercial tier). Price: what Ket bills (the catalog) always wins; source prices are informational. Context window: catalog first.
- `provider.best.<metric>` holds the winning value and `provider.best.sources.<metric>` its source; hooks override this by reading one namespace directly (`provider.openRouter.outputSpeed`) or with `ctx.benchmarks.blend(target, metric, weights)`.

### 13.6 Script API

Types in both `.d.ts` copies (03 §7; planned with #318 and absent until built). Available read-only in every AI request context (`ai.onRequest.initialPickModel`, `ai.onRequest.onError`, **ai.onRequest.resolveAlias** when R-27 lands, `ai.onRequest.beforeSend`, `ai.onResponse`, the `ai.conversation.*` hooks, **ai.search.pickEngine** and the other search hooks) and through `ai.models()` in any script with `ai: ["decide"]` (jobs, crons, routes). The `forDeciding()` rendering of `utils.smartDecide` adds the linked intelligence index, cost per task and speed when present.

```ts nocheck owner examples (R-35), with the spelling artificialAnalysis
ai.onRequest.initialPickModel = (ctx) =>
  ctx.models.sortBy("benchmarks.artificialAnalysis.generic.intelligence", "desc")[0];   // missing values last
ai.onRequest.initialPickModel = (ctx) =>   // the owner's raw form; ?? keeps unlinked models last
  ctx.models.sort((a, b) => (b.benchmarks.artificialAnalysis.generic.intelligence ?? -1) - (a.benchmarks.artificialAnalysis.generic.intelligence ?? -1))[0];
ai.onRequest.initialPickModel = (ctx) => {
  const front = ctx.benchmarks.artificialAnalysis.attractiveQuadrant("generic.intelligence", "generic.costPerTask");   // Pareto front of the env's models
  return { chain: front };
};
ai.onRequest.initialPickModel = (ctx) =>   // the endpoints of one model, fastest first (Ket-measured, else OpenRouter, else AA)
  ({ chain: ctx.targets.sortBy("provider.best.outputSpeed", "desc").map((t) => t.ref) });
const briefcase = ctx.models("smart").benchmarks.artificialAnalysis.bench("AA-Briefcase v1.1");   // number | undefined
const legal = ctx.models("smart").benchmarks.artificialAnalysis.topic.legal;                       // number | undefined
const usOpen = ctx.models.filter((m) => m.properties.artificialAnalysis.openSource === true && m.properties.artificialAnalysis.country.us);
const fast = ctx.benchmarks.paretoFront(ctx.targets, "provider.best.outputSpeed", "provider.best.priceOutputPerMTok");
```

- **Missing data never throws.** `benchmarks`, each namespace, `generic`, `topic`, `properties.artificialAnalysis` and `country` are always objects; their leaves are `undefined` when the model is unlinked, the source lacks the value or the install's tier does not include it (`linked: false`, `source.version: null`). `sortBy` puts items without the value last and `paretoFront` leaves them out; a raw `sort` comparing `undefined` gives an unspecified order, so the docs show `?? -1`.
- **Metric paths** (`MetricPath`): dotted paths below the item (`"benchmarks.artificialAnalysis.generic.intelligence"`, `"benchmarks.ket.support_quality"`, `"provider.best.ttftMs"`, `"measured.latencyMs"` for search engines); `attractiveQuadrant` takes paths relative to `benchmarks.artificialAnalysis` (the owner's `"generic.intelligence"`). Each known metric has a direction (cost, price, latency, TTFT, error rate: lower is better; the rest higher), used by `paretoFront` / `attractiveQuadrant` (the items no other item beats on both metrics) and by `sortBy(path)` without a direction. `bench(name)` takes an AA field key (`aa_briefcase_elo`) or its display name ("AA-Briefcase v1.1", from a name table shipped with the kind).
- **Properties** (`model.properties`): `vision`, `visionVideo`, `document`, `audio`, `thinking`, `thinkingEffort` (levels), `tools`, `jsonSchema`, `contextWindow` from the catalog (AA `modalities` fill gaps); `artificialAnalysis.openSource` (`licensing.is_open_weights`), `.creator`, `.country` (`code` plus `us`, `china`, `eu`, `other`, from the creator's country, Pro), `.releaseDate`, `.parametersTotal`, `.parametersActive`; `openRouter.popularityRank` (rankings, with a key).
- **Search engines** in **ai.search.pickEngine**: `ctx.searchEngines` (`SearchEngineInfo[]` with `sortBy`; `paretoFront` works on it) carries `measured` (Ket: `latencyMs` p50, `speed` = 1000 / p50, `successRate`, `costMicros` per search, `results` average, `tokens` average formatted size, `searches` over 7 days) and `benchmarks.ket.<slug>` (an eval linked to an engine gives its accuracy); `benchmarks.artificialAnalysis` is present with every leaf `undefined`, because AA publishes its Search Index on the website only and copying it in would be redistribution.
- **Routing rules** (04 §7.2): KEX variables `model.benchmarks.<path>`, `model.properties.<path>`, `provider.best.<metric>`, `provider.measured.<metric>`, `provider.openRouter.<metric>`, `provider.artificialAnalysis.<metric>` (e.g. `provider.artificialAnalysis.outputSpeed > 80`), and a rule field `order_by: "<metric path> desc"` that orders the alias's targets before the weighted pick.
- **R-27 cache.** New dep root `benchmarks` (and `benchmarks.<source>`): its fingerprint is the snapshot versions of the org's sources plus the links version, not the data, so a cached pick re-runs after every sync or link change; a hook that reads benchmarks without declaring the dep may be stale until its TTL (R-27's rule).
- **Attribution header.** When a routing decision used AA or OpenRouter data (a pick hook read any field of those namespaces, which the ctx accessors record per invocation and the R-27 cache stores with the value; a routing rule used such a variable; or `forDeciding()` included it), the response carries `ket-route-data: artificialanalysis` and/or `openrouter` (comma-separated) and `route_trace` lists the sources with their versions. The header carries no values.

### 13.7 Terms and attribution in Ket

- Data stays inside the install: dashboard members and `sk`/member Ops only. It is never sent to `vk` callers, never in public links, embeds or share exports (08 §2.14), never in CSV/XLSX/PDF/PNG exports (15 §6). The response header names sources, not values.
- The AA install form shows AA's terms in short (internal use on Free, no redistribution, no competing ranking product, attribution) and needs an explicit "my AA plan covers this use" confirmation, recorded in the audit log. Ket ships no AA data.
- Dashboard (08): every view of AA data shows the official AA logo (brand kit SVG in its own colours with clear space: an exception to DESIGN.md's monochrome logo rule) with "Source: Artificial Analysis" linking to https://artificialanalysis.ai/ and the access date (`fetched_at`); charts carry the logo on the chart; values Ket derives (Pareto fronts, `best`) say "Based on data from Artificial Analysis" and "not endorsed by Artificial Analysis". OpenRouter data shows "Source: OpenRouter (openrouter.ai), as of <date>" (with the CC BY 4.0 notice for Data API values) and the simple-icons `openrouter` mark.
- Ket measurements sit beside the external numbers on the alias, model and status pages (30-day uptime, TTFT and throughput from #165), each column labelled with its source and sample count.

## 14. Pick results with fallback chains (R-35)

### 14.1 What exists

`ai.onRequest.initialPickModel` already returns `ModelRef | alias | (ModelRef | alias)[] | undefined`, the array being a cross-alias fallback chain (04 §7.3, stage 7 of §7.1); 03 §6.2 rule 7 validates `ModelPick` as an alias or id string, a list, `{model}` or `{chain}`; `ai.onRequest.onError` returns a `ModelPick` to retry with; **ai.onRequest.resolveAlias** (R-27, branch plan/r27) returns one ModelRef or placeholder. Nothing can say "no fallback".

### 14.2 Unified result

Every pick hook returns the same family of shapes (types in both `.d.ts` copies, 03 §7):

```ts nocheck planned (R-35): ModelPick is in index.d.ts already; SearchEnginePick lands with #307 and #320
type ModelPick = ModelRef | ModelAlias | ReadonlyArray<ModelRef | ModelAlias>
  | { model: ModelRef | ModelAlias; disableFallbacks?: boolean }
  | { chain: ReadonlyArray<ModelRef | ModelAlias>; disableFallbacks?: boolean }
  | undefined;
type SearchEnginePick = string | ReadonlyArray<string>
  | { engine: string; disableFallbacks?: boolean }
  | { chain: ReadonlyArray<string>; disableFallbacks?: boolean }
  | undefined;
```

Pick hooks: `ai.onRequest.initialPickModel`, `ai.onRequest.onError`, **ai.onRequest.resolveAlias** (when R-27 lands) and **ai.search.pickEngine**. Other "pick"-semantics hooks (`flags.evaluate:<key>`, `computed.compute:<key>`, **ai.search.format**) return values, not destinations, and have no fallback notion.

Semantics, with `disableFallbacks` unset meaning `false`:

- **Single value, `disableFallbacks: false`**: today's behaviour. An alias expands to its targets (weights, strategy, sticky, §7.6); the attempt loop retries and falls back over them (§7.7), then over the requested model's other routes as today.
- **Array** (or `{chain}`): an ordered chain of entries. Each entry expands to its targets as above; entries are tried in order; the requested model is **not** appended after the chain (the hook owns the plan). `onError` may still extend it.
- **`disableFallbacks: true`**: each entry is tried on exactly one target (the weighted pick of §7.6, or the raw ModelRef); no retry on another target, no `onError` extension, no appended entries. When that attempt fails, the request fails with the attempt's error (`no_healthy_target` when every target of the entry has an open breaker). For a chain, it applies per entry: one target per entry, entries still in order.
- **Breakers and filters** (stage 5: capabilities, context, data policy, budgets, key allowlist, open breakers) apply to every entry at use time; an entry with no eligible target is skipped (recorded in `route_trace`), or fails the request under `disableFallbacks`.
- **Weights**: a hook's chain order wins over weights between entries; weights apply only inside an alias entry.
- **R-27 cache**: the whole pick (shape and `disableFallbacks`) is the cached value; placeholders keep late binding, and breakers, filters and weights are evaluated at use time, never cached.
- **resolveAlias** may return an array for one placeholder: the entry becomes that chain (flattened into the outer chain; at most 3 hops, at most 10 entries in total, else `invalid_result`).
- **pickEngine**: the same rules over search engines (§3.5): an array is the chain for this search; `disableFallbacks` stops the chain after the first engine.
- `route_trace` records `pick: {shape, entries, disableFallbacks}`; the request row's `route_reason` stays `hook`.

## 15. Script HTTP response cache (R-35)

`utils.fetch` (bridge op `net.fetch`, 03 §5.5) gets an opt-in response cache. Default: **no caching** unless `cache` is set. The global `fetch()` keeps standard semantics (its `cache` is the browser enum, ignored by workerd).

```ts nocheck example (types are in index.d.ts: FetchCacheOptions)
// pricing data once an hour, shared by every script of the project in this env
const r = await utils.fetch("https://example.com/prices.json", { cache: { ttlMs: 3_600_000, shared: true } });
// follow the server's Cache-Control / ETag, never longer than a day
const s = await utils.fetch("https://api.example.com/status", { cache: { mode: "http", maxTtlMs: 86_400_000 } });
r.headers.get("ket-cache"); // "hit" | "stale" | "revalidated" | "miss" | "bypass"
```

- **Modes.** `ttl` (default when `ttlMs` is given): the response is fresh for `ttlMs`, whatever its headers say, except `no-store` and `private` (skipped unless `force: true`). `http` (`cache: "http"` or `{mode: "http"}`): RFC 9111 as a **shared cache** per scope: freshness from `s-maxage`, else `max-age`, else `Expires` − `Date`, minus `Age`; no heuristic freshness (a response without explicit freshness is stored only when it has a validator and is then revalidated on every use); `no-store` is never stored; `no-cache` and `must-revalidate`/`proxy-revalidate` revalidate when stale or always (`no-cache`); `private` is stored only when the key is per script (not `shared`), since the scope then is one trusted script; `stale-while-revalidate` and `stale-if-error` from the response (or the option of the same name, whichever is smaller) serve stale while one background revalidation runs, or on a 5xx/timeout; `Vary` adds the named request headers to the key (`Vary: *` is not stored). Revalidation sends `If-None-Match` / `If-Modified-Since`; a `304` refreshes the stored headers and freshness. `maxTtlMs` caps the header-derived lifetime.
- **Bounds.** Every lifetime (fresh plus stale windows) ≤ 7 days; body ≤ 1 MiB per entry (larger responses pass through uncached with `ket-cache: bypass`); only `GET` and `HEAD` by default; a `POST` (or any other method) is cached only with an explicit `key`; responses with status 200, 203, 204, 300, 301, 304, 404, 405, 410, 414, 501 (RFC 9111 §4 heuristically cacheable codes) are stored in `http` mode, any 2xx in `ttl` mode.
- **Key.** `sha256(env, script id unless shared, method, final URL after secret-ref substitution and redirects, the `vary` request header values)`, or `sha256(env, script id unless shared, key)`. Secret values never enter the key in clear (the substituted URL is hashed, and the stored response is the masked one the script would get, 03 §5.5). `shared: true` makes the entry visible to every script of the project in this env.
- **Store.** The same per-env node-local Cachex LRU as the R-27 hook output cache, with one memory bound for both (the hook cache's setting; until R-27 lands, #319 creates the store and R-27 reuses it). Cross-node: when Valkey is configured (OD-44, optional), `shared` entries are written through to it (`ket:fc:<key>`, the same TTL) and read on a local miss; without Valkey each node warms on its own. `scripts.cache.clear` (R-27's Op) also drops fetch entries; until R-27 lands the Op arrives with #319.
- **Observability.** The invocation log and the `net.fetch` span carry `cache: hit | stale | revalidated | miss | bypass` and the entry age; per-script hit rates show beside the R-27 hook cache rates. R-27 read-only cached hooks may use the cache (GET/HEAD).
- **Egress.** A hit makes no request, so it does not count against the egress counters; a revalidation does. The egress policy (03 §5.5) is checked on every miss and revalidation, so a policy change is effective at once (hits of a now-denied host are refused: the policy check runs before the cache lookup).

## 16. Risks and open questions (defaults chosen)

- **Vendor churn**: three of the sixteen engines appeared in the last year and Perplexity moved Sonar under its Agent API in 2026-09; kinds are data plus a small mapper, every vendor fact is `[verify]`-checked by the live smoke, and a broken kind can be replaced by a script engine without a release. Default: ship all sixteen; TinyFish with price 0 until its pricing is clear.
- **Gemini 3 search counts are not reported** (uncited queries are billed). Default: estimate from `webSearchQueries` and flag `usage_estimated`.
- **Mixed turns** need state between client requests (the ledger). Default: split with the ledger; a miss degrades to the history the client sent. Alternative rejected: re-asking the model without the client calls (changes the turn, breaks Anthropic thinking signatures).
- **Ledger in the app DB** is a read outside ETS on a request path (04 A2). Default: accepted only for continuation requests of a mixed turn without a conversation id; conversation requests use the owner state.
- **Progress events and SDKs**: OpenAI SDKs yield unknown SSE events as chunks. Default: `native` progress only (format-native shapes), `ket` mode opt-in.
- **Anthropic `search_result` blocks** in tool results depend on model support. Default: on for catalog rows marked `search_result_blocks`, numbered text otherwise.
- **Script engine id**: the owner suggested **ai.search.provider:&lt;slug&gt;** (kept); other keyed families use `<namespace>.<method>:<key>`, so the plain id here is the family name. Default: keep the owner's name.
- **Trigger on results** (`phase: "result"`): added so analytics see both halves of a call. Default: on; filter with `hook({when: "call.phase == 'call'"})`.
- **vk default `allowed_ket_tools`**: `web_search` and `web_fetch` cost money per call. Default: allowed (budgets and `max_uses` bound them); admins narrow it per key.
- **Is J v1?** Default: yes (owner request, R-2 has no MVP tier), so #128 depends on #300–#324; batch-2 engines may close as "API changed" without blocking.
- **AA terms and model selection (R-35).** AA forbids building a competing benchmark, ranking or model-selection product (Data Platform Terms §2.5), and its Free tier is for internal use only. Ket is self-hosted: each install fetches with its own key, shows the data only to its own members, uses it in its own routing and ships no AA data. Default: the integration is opt-in, its form states the terms and requires the admin to confirm their plan covers the use; the docs say plainly that the install owner, not Ket, holds the AA agreement. If AA objects to routing use, only the routing exposure (header, KEX variables, hook fields) has to be switched off; the dashboard comparison stays.
- **AA provider data is Commercial only**, and AA has no uptime field. Default: provider picking uses Ket measurements and OpenRouter first (§13.5); AA provider fields are empty on Free and Pro.
- **AA effort variants** are separate entries named by effort, with no effort field. Default: the effort is parsed from the name for suggestions and confirmed by an admin.
- **AA `performance` medians return null from 2026-12-10.** Default: read `performance_v3` only.
- **OpenRouter terms**: the Data API is CC BY 4.0; the plain lists have no stated license and the ToS forbid scraping the site. Default: only documented API endpoints, at most hourly, with the citation; Data API values carry the CC BY notice.
- **No AA search-tool data in the API.** Default: search engine picks use Ket measurements and Ket evals; the AA namespace is present but empty.
- **Shared cache memory** (§15): script fetch entries and R-27 hook results share one bound. Default: one LRU, so a script that caches large responses can evict hook results; the script page shows both hit rates.
- **Planned types on master**: `FetchCacheOptions`, `disableFallbacks` and the benchmark types are in the shipped `.d.ts` before the runtime has them (marked planned). Default: accepted so the plan stays mergeable and scripts can be written ahead; a script that uses them before #318/#319/#320 land gets `undefined` (benchmarks) or an ignored option (cache, `disableFallbacks`).
- **Dependencies on unmerged plan branches**: script inference (#218, R-29, branch plan/g) and R-27 caching (#209/#210, branch plan/r27). Default: #304 and #309 depend on #218; §6.8 applies when R-27 lands, with no row depending on it.
