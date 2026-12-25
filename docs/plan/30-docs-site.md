# 30 — Docs site

Status: v1 plan · 2026-12-11. Owner ruling R-50 (10-decisions Part 2), which reverses R-4's "no docs site". Roadmap **Milestone H** (09, #600–#614). This file is binding for the Ket docs site: the `apps/docs` app (React Router 8 framework mode), how it renders the repo's markdown and the generated references, its design, the in-browser mock that runs every "try it" panel, search, the site's docs MCP server, `llms.txt`, versioning, the deploy targets (Cloudflare Pages, Vercel, Netlify, Docker), the hidden `[docs]` table of `bill.toml`, Ket's `/docs` proxy, and the agent's docs sources and settings.

Why a new file: 07 §7 and 08 §4 designed docs as markdown read on GitHub, in the dashboard help sheet and through the docs MCP of each instance. R-50 adds a rendered site with interactive references, a second docs MCP (the site's), per-release versions and ways for an instance to pick its docs source. Those cut across 01, 07, 08 and 11, so they are designed here once and the other files point here.

**Markdown in the repo stays the source of truth for prose** (R-50). The site renders it; nothing is written for the site only. Every reference page is generated from a source that already exists (§5.2). **Try-it panels always run against a mock in the browser, never a real Ket** (owner ruling, §8). No type sketch in this file is type-checked: blocks are `text`, `toml` or `json`.

## 1. Goals and non-goals

Goals

- **G1 One site from the repo.** `docs/**` (minus `docs/plan` and `docs/spikes`) renders as a fast, static-first site with navigation, search and versions. A page reads the same on GitHub and on the site.
- **G2 Extensive references, generated.** Every Op (its REST route and its MCP tool on one page), every script global and util, every hook and its ctx type, every webhook event, every env var and every `bill.toml` key has a page or a table row with field-level coverage (type, required, default, enum, constraints, description), at least one example and a try-it panel. All of it comes from the sources of §5.2.
- **G3 Try it, safely.** Each reference has an interactive panel that runs in the reader's browser against a mock built from the OpenAPI document and the Op examples. Nothing leaves the browser.
- **G4 Two ways to run.** The same app deploys to Cloudflare Pages, Vercel and Netlify (static pages plus one function), and ships as its own Docker image `ghcr.io/<org>/ket-docs`. A hidden `[docs]` table in `bill.toml` makes `ket-setup` run that container next to Ket, reached at `<KET_PUBLIC_URL>/docs` (§13).
- **G5 Modern wiki features, each switchable** (§12.4): full-text search, a docs MCP server, `llms.txt`/`llms-full.txt`, a markdown twin of every page, copy-as-markdown, "open in AI", versions per Ket release, edit links, and the extras of §15.
- **G6 Agent docs offline by default.** The image keeps bundling the docs markdown with a local search index (07 §7); the agent gains a "list sections" tool. Settings can point the agent at a docs MCP (the instance's own docs container or the public site) and can download or refresh the docs markdown into the instance. Every one of these is an Op (R-3).
- **G7 Extremely minimal design.** Mintlify-like structure, `apps/web/DESIGN.md` tokens and look: hairlines, one accent, no shadows, no decoration (§7).

Non-goals

- No CMS and no in-browser editing: edit links open the repo (§11.3).
- No try-it against a real instance, not even "your own" (owner ruling). The panels show how to call a real instance as copyable code only.
- No MDX or JSX in content: pages stay plain GitHub-flavored markdown. Interactive parts attach to generated data or to fence info strings that GitHub shows as normal code blocks (§6.3).
- No translations in v1 (Later). No comments or discussions. No tracking by default (§15, analytics off).
- No change to the instance's own bundle rule: an instance's bundled docs still match its own code (07 §7); the site adds versions, the instance does not serve them.
- No live Cloudflare, Vercel, Netlify or GitHub in tests; Docker images are built only by manual workflows (R-25). No benchmarks run by agents (owner rule); size budgets are file sizes checked in CI.

## 2. What exists today

| Piece | State | Plan |
|---|---|---|
| Generated references | Built (#121): `mix ket.docs.gen` writes `docs/reference/api/<tag>/<operationId>.md` (1 185 Ops) and `docs/reference/mcp/<toolset>.md` from `server/priv/openapi/ket.json` and `Ket.Ops.Catalog`; `pnpm docs:gen` (`scripts/docs/gen-script-ref.mjs`) writes `docs/reference/scripts/*.md` from `@ket/script-types`; `mix ket.gen.hooks`, `mix ket.gen.webhooks`, `mix ket.gen.ai_params` write `hooks.md`, `webhook-events.md`, `ai-parameters.md`; CI job `docs` runs `pnpm docs:check` (staleness, links, snippets) | 08 §4.3, §4.4 |
| OpenAPI | `server/priv/openapi/ket.json` (8 MB, committed, kept current by CI's `openapi` job): every Op with `x-ket-examples` (1 130 of 1 185), `x-ket-errors`, `x-ket-permission`, `x-ket-scope`, `x-ket-risk`, `x-ket-confirm`, `x-ket-page`, `x-ket-idempotent`, `x-ket-long-running`, `x-ket-dry-run` | 08 §3.1 |
| Script types | `packages/script-types/index.d.ts`, `hooks.json` (51 families with `ctx_schema`, `sync`, `background`, `ops_allowed`), `examples/owner-*.ts` | 03 §7 |
| Env catalog | `deploy/compose/.env.example` and the generated `packages/setup-cli/src/env-catalog.ts`; `Ket.Config` (NimbleOptions) | 01 §10.4 |
| `bill.toml` | `packages/setup-cli/src/{toml,bill,plan}.ts` (zero-dependency TypeScript; `plan.ts` is pure: answers → Docker steps); hand-written `docs/reference/bill-toml.md` | 11 §12 |
| Bundled docs | `deploy/docker/Dockerfile` copies `docs/` (without `docs/plan`) to `priv/docs`; `Ket.Docs` reads it (BM25 index per root in `persistent_term`, `llms_txt/0`, `script_api/1`) | 07 §7 |
| Docs Ops and MCP | `docs.search`, `docs.read`, `docs.script_api` (permission `mcp:connect`, toolset `docs`); MCP tools `docs_search`, `docs_read`, `docs_script_api`; resources `ket://docs/llms.txt`, `ket://docs/{+path}`; `/mcp?profile=docs`; `KET_MCP_PROFILE`, `KET_MCP_PUBLIC_DOCS` | 07 §3.11, §4.4 |
| Raw markdown over HTTP | Not built: `GET /docs/<path>.md`, `/llms.txt`, `/llms-full.txt` of 07 §7 and 08 §4.5 are planned but `KetWeb.PathDispatch` has no `/docs` route yet. `KET_DOCS_URL` (default `<KET_PUBLIC_URL>/docs`) is registered | built by #609 |
| Help sheet | 08 §4.5: `?` links open the bundled `.md` in a sheet | unchanged; gains "Open in docs" (§14.6) |
| #122 recipes, #123 llms.txt and docs MCP | Not built | folded into #613 and #605/#609/#611 (§19) |

## 3. Framework and versions

React Router v8 in **framework mode** (the Vite plugin `@react-router/dev`, route modules with loaders, prerendering, server builds per platform) is the React successor of Remix. Remix 3 is not used. Facts read from npm on 2026-12-11:

- `react-router` latest is 8.5.4 (published 2026-12-09); **pin 8.5.3** (2026-11-24), the newest release at least two weeks old, for every `@react-router/*` package. 8.x has shipped a minor about monthly since 8.3.0 (2026-07-22).
- `@react-router/dev@8.5.3`: engines `node >=22.22.0` (repo pins Node 24.22.3), peers `vite ^7 || ^8` (repo pins 8.3.8), `typescript ^5.1 || ^6 || ^7`, optional `wrangler ^4`, `@vitejs/plugin-rsc` and `react-server-dom-webpack` (RSC mode, not used). Config keys used: `ssr`, `prerender`, `basename`, `buildEnd`, `presets`, `routeDiscovery`.
- `@react-router/cloudflare@8.5.3` exports `createPagesFunctionHandler` and `createRequestHandler`.
- `@vercel/react-router@1.3.7` (2026-09-29, latest) peers `@react-router/dev 7` and `@react-router/node 7`: **not v8-ready**. Decision: own Build Output API writer (§12.2).
- `@netlify/vite-plugin-react-router@4.0.0` (2026-06-18; 4.0.1 is from 2026-12-07) peers `react-router >=7.9.0`, `vite >=6`. **[verify]** that its output works with 8.5.3 in #607; fallback: the same kind of own writer as Vercel.
- `@cloudflare/vite-plugin` (2.0.0 published 2026-12-08) targets Workers, not Pages, and is too new: not used.

Pins (exact; checked on npm 2026-12-11; each at least two weeks old):

| Package | Version | Use |
|---|---|---|
| `react-router`, `@react-router/dev`, `@react-router/node`, `@react-router/serve`, `@react-router/cloudflare` | 8.5.3 | framework, Node server (Docker), Pages function |
| `react`, `react-dom` | 19.3.1 | same as `apps/web` |
| `vite` | 8.3.8 | same as `apps/web` |
| `tailwindcss`, `@tailwindcss/vite` | 4.3.5 | same as `apps/web` |
| `typescript` | 7.0.2 | same as `apps/web` |
| `isbot` | 5.2.4 | `entry.server` bot detection (React Router default) |
| `unified` | 11.0.5 | markdown pipeline |
| `remark-parse`, `remark-gfm`, `remark-rehype` | 11.0.0, 4.0.1, 11.1.2 | markdown → HAST |
| `rehype-slug` | 6.0.0 | GitHub-style heading ids (same slugs as `Ket.Docs.read/2` sections) |
| `hast-util-to-jsx-runtime` | 2.3.7 | HAST → React with house components |
| `shiki` | 4.6.0 | build-time highlighting, CSS-variable themes, no runtime highlighter |
| `minisearch` | 7.2.0 | search index (build and browser, and the site's MCP) |
| `ajv` | 8.20.0 | build only: standalone validators for the mock (no Ajv in the browser) |
| `sucrase` | 3.35.1 | lazy: strips TypeScript in the script try-it |
| `wrangler` | 4.168.0 | dev only: `wrangler pages dev` local smoke and the deploy workflow |
| `@netlify/vite-plugin-react-router` | 4.0.0 | Netlify target |
| `vitest` | 5.1.1 | unit tests |
| `@playwright/test` | 1.65.1 | e2e and screenshot reviews |
| `@modelcontextprotocol/client` | 2.4.0 | tests only: MCP conformance (already used by `packages/cli`) |

The site's MCP server is in-house (§10), like Ket's (07 A3): three tools over stateless JSON-RPC need no SDK, and an SDK transport tied to Node would not run in a Pages or Netlify function.

## 4. App location and layout

`apps/docs`, pnpm workspace package `@ket/docs` (private, AGPL-3.0). It reads content from the repo root at build time and never copies it into `apps/docs`.

```text
apps/docs/
├─ react-router.config.ts     # ssr, prerender list from the page tree, basename from DOCS_BASE, buildEnd → adapters
├─ vite.config.ts
├─ app/
│  ├─ root.tsx                # shell: top bar, sidebar, content, TOC; <script src="_config.js"> (§12.4)
│  ├─ routes.ts               # page routes from the page tree; resource routes below
│  ├─ routes/
│  │  ├─ page.tsx             # every docs page (hand-written and generated) by path
│  │  ├─ page-md.ts           # <path>.md: raw markdown twin
│  │  ├─ llms.ts              # llms.txt, llms-full.txt, <tab>/llms-full.txt
│  │  ├─ search-api.ts        # api/search (no-JS search, MCP)
│  │  ├─ mcp.ts               # mcp (Streamable HTTP, §10)
│  │  ├─ bundles.ts           # bundles/index.json and bundle files (§14.3)
│  │  ├─ config-js.ts         # _config.js (feature switches)
│  │  └─ health.ts            # _health (Docker)
│  ├─ components/             # Shell, Nav, Toc, Callout, Tabs, CodeBlock, FieldTable, Badge, SearchDialog, VersionSelect, TryIt*
│  ├─ content/                # pipeline: tree, nav, markdown → HAST, references, search index, versions
│  ├─ mock/                   # mock engine, worker, store, samplers, MCP shim (§8)
│  └─ tryit/                  # panels: REST, MCP, script, hook, webhook, bill, env (§8.4–§8.8)
├─ adapters/                  # vercel.ts (Build Output API), netlify check, pages.ts (_routes.json, _headers)
├─ functions/[[path]].ts      # Cloudflare Pages function (createPagesFunctionHandler)
├─ scripts/                   # data.mjs (sources → .data/), versions.mjs, check-*.mjs
├─ test/                      # vitest; e2e/ (Playwright)
└─ .data/                     # build output of scripts/data.mjs, gitignored
deploy/docker/docs.Dockerfile # the ket-docs image (§12.3)
```

Tokens: #600 moves the token block of `apps/web/src/styles.css` (between its theme markers) into `packages/ui/styles/tokens.css`, imported by both apps, so the docs site and the dashboard share one source. The theme editor and derivation stay in `apps/web`; the site uses the two default themes.

## 5. Content pipeline

### 5.1 Build steps

1. `scripts/versions.mjs` resolves the versions to build (§11) and, for each non-current version, extracts that ref's sources with `git archive` into `.versions/<x.y>/`.
2. `scripts/data.mjs` reads the sources of §5.2 per version and writes `.data/<version>/`: the page tree, nav, per-page HAST (JSON), reference data split per tag, the mock spec and validators, the search index, `llms*.txt`, the bundle tarball.
3. `react-router build` prerenders every page route of every version from `.data/` (`prerender` returns the full path list) and builds the server for the target (§12).
4. `buildEnd` runs the target adapter and the output checks (§16).

Static hosts' builders have Node and no Elixir, so every input is a committed file: step 2 never calls `mix`.

### 5.2 Sources (nothing written twice)

| Content | Source (committed) | Generator |
|---|---|---|
| Prose pages | `docs/**/*.md` except `docs/plan/`, `docs/spikes/` | hand-written |
| Navigation and order | the link lists of each folder's `README.md` (title, link, one-line description) | hand-written once; also what GitHub readers see |
| REST + MCP per Op | `docs/reference/api/**` markdown (#121) plus `server/priv/openapi/ket.json` for fields, examples, errors and metadata | `mix ket.docs.gen` |
| MCP tool facts | **new** `docs/reference/data/mcp.json`: tool name, toolset, exposure, read-only, input schema, resources, prompts | `mix ket.docs.gen` (#601) |
| Script API | `docs/reference/scripts/**` plus **new** `docs/reference/data/script-api.json` (symbols, signatures, JSDoc, members, examples) | `pnpm docs:gen` (#601) |
| Hooks and ctx types | `packages/script-types/hooks.json` (ids, sync/background, `ctx_schema`, `ops_allowed`, deadlines) and `index.d.ts` | `mix ket.gen.hooks` |
| Webhook events | `docs/reference/webhook-events.md` plus **new** `docs/reference/data/webhook-events.json` (payload schema and example per event) | `mix ket.gen.webhooks` (#601) |
| AI parameters | `docs/reference/ai-parameters.md` | `mix ket.gen.ai_params` |
| Env vars | **new** `docs/reference/env-vars.md` and `docs/reference/data/config.json` from `Ket.Config` (name, type, default, enum, live or restart, secret, group, meaning) joined with `.env.example` comments | `mix ket.docs.gen` (#601) |
| `bill.toml` | `packages/setup-cli/src/bill.ts` gains a key table (key, type, default, derived, values, text) that both its validator and the generator read; `docs/reference/bill-toml.md` keeps its prose and gets its tables regenerated between markers | `pnpm --filter setup-cli docs:gen` (#601) |
| Errors, permissions | **new** `docs/reference/errors.md`, `permissions.md` from `Ket.Error` and `Ket.Authz` (08 §4.3 planned them) | `mix ket.docs.gen` (#601) |
| Owner example scripts | `packages/script-types/examples/owner-*.ts`, recipes `docs/recipes/<slug>/` (#613) | hand-written, tested |

The `docs` CI job's drift check (`git diff --exit-code`) covers every new generated file. `docs/reference/data/` is marked `linguist-generated`.

### 5.3 Markdown rules

- GitHub-flavored markdown only. Title = the first `# H1`; description = the first paragraph. No YAML front-matter (GitHub would show it as a table). Optional page metadata goes in one HTML comment on the first line, invisible on GitHub: `<!-- ket: aliases=guides/old.md order=3 hidden -->`.
- Callouts use GitHub's alert syntax (`> [!NOTE]`, `[!TIP]`, `[!WARNING]`, `[!CAUTION]`, `[!IMPORTANT]`), rendered as the site's Callout.
- Tabs: consecutive fences with a `tab="…"` info string become one tab group (GitHub shows them in a row).
- Interactive embeds are fence info strings that GitHub shows as plain code: ` ```tryit op=flags.list ` (REST panel with the body as the prefilled request), ` ```tryit hook=ai.onRequest.initialPickModel ` (script runner with the body as the script). Generated reference pages need none: their panels attach by page kind.
- Links stay relative `.md` links (they work on GitHub); the pipeline rewrites them to site URLs and fails the build on a broken link or anchor.
- Heading anchors use GitHub's slug rules (`rehype-slug`), the same as `Ket.Docs.read(path, section)`, so `docs_read` sections and site anchors agree.

### 5.4 URLs

A page's URL is its path under `docs/` without `.md`, with `README` dropped: `docs/hosting/docker.md` → `<base>/hosting/docker`, `docs/reference/api/flags/flags.list.md` → `<base>/reference/api/flags/flags.list`. `<url>.md` is its markdown twin. `<base>` is `DOCS_BASE`: `/docs` in Docker and behind Ket, `/` on a public domain (§12.1). Aliases answer `301` to the new path (static targets: generated redirect files; Docker: the server).

### 5.5 As built (Milestone F, #600)

- **HTML, not HAST.** `scripts/data.mjs` renders each page with unified (remark-parse, remark-gfm, a GitHub-alert plugin, remark-rehype, rehype-slug, a rewrite pass) to an HTML string with Shiki already applied; `.data/<version>/pages/<path>.json` holds `{html, toc, md}` and the page renders it with `dangerouslySetInnerHTML`. Copy buttons, code tabs and internal links work through delegated handlers on the article, so `hast-util-to-jsx-runtime` is not used. Shiki 4.6 has no CSS-variables theme: `app/content/highlight.ts` defines one whose colors are `var(--code-*)`, so one render serves both themes. Raw HTML in markdown passes an allowlist; any other tag is shown as text.
- **Twins in middleware.** The page route's middleware answers `<url>.md` and `Accept: text/markdown` (without `text/html`) for the same path list (aliases `301`, unknown `404`, `Vary: Accept`); there is no separate `page-md` route. Links in a twin point at other twins.
- **Basename.** React Router's basename must start with Vite's `base` during prerender, so it is `/docs/` (trailing slash) and `base` is `/docs/`. Prerendered files land in `build/client/docs/…`; `react-router-serve` mounts `build/client` at `/docs/`, so in Docker pages render on the server from `.data/` and the prerendered HTML is what static targets (#607) publish.
- **Tabs and sections.** The tabs are the folder READMEs that `docs/README.md` (new, the home page) links to. A README list item contributes every link of its first paragraph; a table contributes the first link of each row; a heading or a `Label:` paragraph before a list names a sidebar section. A page inside a folder that the same README lists is shown once, in that folder's group. Pages no README lists are appended to the nearest README's group, by `order` then title; `hidden` pages are left out. Groups with more than 60 descendants (the 1284 API pages) are collapsed unless they hold the current page, so the loader ships a pruned tree.
- **Assets.** Images and other non-markdown files that pages link to under `docs/` are copied to `public/_files/<repo path>`; links outside `docs/` (or into `plan/`, `spikes/`) go to `DOCS_REPO_URL/blob/DOCS_REF/…` when set, else they become plain text.
- **Tokens.** The dashboard's `:root`/`.dark` blocks moved to `packages/ui/styles/tokens.css`; both apps import that file and the theme-derive drift test reads it.
- **Size budget.** `pnpm --filter @ket/docs check:size` checks initial JS ≤ 90 KB gz, CSS ≤ 20 KB gz and a reference page's HTML ≤ 150 KB. It was not run (no-benchmark rule); the build output shows React 19 plus React Router 8 near 110 KB gz of initial JS, over the budget. Trimmed since, with the budgets unchanged (§16).

## 6. Information architecture

### 6.1 Tabs

The top bar has six tabs; each is a folder of `docs/` with its own sidebar.

| Tab | Folder | Content |
|---|---|---|
| Get started | `get-started/` | what Ket is, the 5-minute self-host quickstart, first event, first flag, first script, SDK setup per language, features tour, architecture |
| Scripts | `scripts/` | concepts (hooks sync and `.background` (R-5), ctx, effects, capabilities, deadlines, durable jobs, cron, imports), writing, testing (`@ket/script-test`, Test panel), deploying (dashboard, CLI, git, branch flags), recipes (owner examples and more), limits, debugging |
| Hosting | `hosting/` | Docker, `ket-setup`, binaries, backends, `ket migrate`, Kubernetes, Railway, reverse proxy and CDN, backups and restore, upgrades, operations, KRM, profiling, script limits, the docs site and the `[docs]` table |
| Admin | `admin/` | members, roles and keys, SSO and 2FA, integrations, alerts, compliance (consent, DSR, retention, DPA and the rest of `docs/compliance`), the agent and MCP clients, instance settings, docs settings |
| Guides | `guides/` | product guides: analytics, query builder, custom views, exporting, request analysis, OpenTelemetry, imports and Ket as a non-collector, forges, form platforms, growth, ad spend, AI satisfaction, time heatmaps, UI Kit |
| API reference | `reference/` | REST and MCP per Op, script API, hooks, webhook events, AI parameters, env vars, `bill.toml`, `.ketbak`, UI Kit files, errors, permissions |

The home page (`docs/README.md`) is a short list of the six tabs with their one-line descriptions and the search box; no hero, no marketing copy.

### 6.2 Moves of today's pages (#613)

Each moved file keeps its old path in `aliases`, so old links, `Ket.Docs.read` on old paths, dashboard help links and the README keep working.

| Today | On the site |
|---|---|
| `docs/features.md`, `docs/architecture.md` | `get-started/features.md`, `get-started/architecture.md` |
| `docs/guides/self-hosting/*` (README, analytics-backends, backups, binaries, cli, docker, kubernetes, migrate, profiling, railway, script-limits, setup-cli) | `hosting/*` (same names) |
| `docs/guides/reverse-proxy.md`, `operations.md`, `krm/platform-monitors.md` | `hosting/reverse-proxy.md`, `hosting/operations.md`, `hosting/krm/platform-monitors.md` |
| `docs/guides/sso-and-2fa.md`, `agent.md`, `mcp.md`, `alerts.md`, `connectors.md`, `consent.md`, `integrations/*` | `admin/` (same names; `integrations/` stays a folder) |
| `docs/compliance/*` | `admin/compliance/*` |
| `docs/guides/` rest: ad-spend-and-roas, ai-satisfaction, custom-views, exporting, forges, form-platforms, growth, ket-as-non-collector, opentelemetry, query-builder, request-analysis, time-heatmaps, `ui-kit/*` | stay in `guides/` |
| `docs/reference/**` | stays; gains `env-vars.md`, `errors.md`, `permissions.md` and `data/` |
| `docs/development.md` | stays; linked from the footer ("Contributing") |
| `docs/spikes/*`, `docs/plan/*` | not on the site, not in bundles (records, not docs) |
| `README.md` links (features, the self-hosting pages, reverse-proxy, mcp, opentelemetry, operations, guides and reference indexes, architecture, development, plan overview) | rewritten to the new paths in #613; one line added for the docs site; the plan link stays |

### 6.3 Page kinds

| Kind | Layout | Interactive |
|---|---|---|
| Prose | content column + TOC | callouts, tabs, `tryit` fences |
| Op | title = Op name; badges method + path, permission, scope, risk, confirm, idempotent, long-running, deprecated; MCP tool name and toolset; script binding when there is one; field tables for path, query, body and response (nested objects expand, enums as chips, constraints, defaults); errors table from `x-ket-errors`; examples | REST panel and MCP panel side by side on wide screens (§8.4, §8.5) |
| MCP toolset | the tools of a toolset with arguments | MCP panel |
| Script global / util | signature, every member with its JSDoc, capability needed, Op it calls, examples | script runner (§8.6) |
| Hook | id, sync and `.background` variants, deadline, ctx type field table, allowed ops, effects, example | hook runner with fixture ctx (§8.6) |
| Webhook event | payload field table, example, signature headers | sign and verify panel (§8.7) |
| Env vars | one table per group: name, type, default, live or restart, secret, meaning; anchors per var | `.env` validator (§8.8) |
| `bill.toml` | one table per bill table | bill validator and dry-run (§8.8) |

"Extensive content" (owner) is written in #613: every tab gets concept pages, task pages and troubleshooting pages, and each generated page is only as good as its source's descriptions, so #601 adds a coverage check that fails on an Op, field, util, hook, event, env var or bill key without a description or example (§16).

### 6.4 As built (Milestone F, #601)

- **Rich pages at build time.** `apps/docs/app/content/reference.ts` replaces the HTML of the generated Op, toolset and script-globals pages (and extends the hook and webhook pages) with HTML built from `ket.json`, `data/*.json` and `hooks.json`; the markdown stays the twin and what GitHub shows. Field ids are `<where>.<path>` (`body.key`, `response.items[].id`, `<tool>.arguments.<arg>`, `<hook>.ctx.<field>`, `<event>.data.object.<field>`, `<global>.<member>`); a recursive `$ref` expands once. Env vars, errors, permissions and `bill.toml` render from their generated markdown tables, with an anchor per row (`#ket_public_url`, `#not_found`, `#flags-read`). The Op page has no script binding badge: nothing maps an Op to a script util yet.
- **Extra data files.** `data/errors.json` (code, HTTP status, meaning from `Ket.Error`) and `data/bill.json` (the `bill.ts` key table, `packages/setup-cli/src/bill-keys.ts`) join §5.2's list. `mcp.json` holds the raw `tools/list` definitions, resources, templates, prompts and the MCP goldens (`goldens.requests`: JSON-RPC requests with the replies of `Ket.MCP.handle` in both eras; `goldens.results`: tool results), replayed by `Ket.MCP.ReferenceTest`; it is about 6 MB, so the Ket image drops `docs/reference/data/` (Ket.Docs reads only markdown). `script-api.json` also has every `Ket` interface with its members and the first example found per hook. Webhook payload schemas are inferred from the committed examples.
- **Hook examples.** A hook whose use no owner example or docs snippet shows gets the assignment it registers (`ai.onRequest.x = async (ctx) => {…}` with its ctx type) as its example.
- **check:coverage.** `apps/docs/scripts/check-coverage.mjs` with `apps/docs/coverage-allowlist.json`: groups `ops`, `script`, `other` list gap ids with a reason, `routes.match` exempts the transport routes (`edge.*`, `api.*`), and `fields.max_undocumented` is a ceiling on schema fields without a description (13 714 of 24 723 at #601). `--update` rewrites the lists; an allowlisted item that is covered now fails the check, so the lists and the ceiling only shrink. It runs in the `docs-site` job before the build.

### 6.5 As built (Milestone F, #613)

- **Moves and aliases.** The §6.2 moves are done; every moved hand-written page names its old path in `aliases=`, and `mix ket.gen.compliance` writes `docs/admin/compliance/` with that line first. `isGenerated` (`apps/docs/app/content/tree.ts`) accepts the metadata line before the `generated by` comment. The site answers an old path with a 301 (a loader redirect is relative to the router's basename); `Ket.Docs.read` resolves old paths too (`Ket.Docs.moved/0`), so server code, Op examples and recorded agent answers that still name `guides/…` keep working. Section names in `llms.txt` turn `get-started` into "Get started".
- **Index pages.** On a `README.md`, a list whose items are all `[Page](page.md): what it covers` (no other link, no nested list) renders as a grid of cards; any other list stays a list.
- **First project.** A fresh install had no way to make a project, so #613 adds the `projects.create` Op (org `projects:admin`, environments `dev` and `prod` unless named, `environment.created` webhooks), `ket admin create --project SLUG` (finds or creates it) and `ket-setup`'s `--project app`. No dashboard button yet.
- **Tabs.** Get started is complete (what Ket is, quickstart, first event, flag and script, SDK pages per language, features tour, architecture, troubleshooting). Scripts, Hosting, Admin and Guides have their indexes over today's pages; their new content comes with the later #613 parts.
- **Scripts tab and recipes (#613 Scripts part).** The Scripts tab has its concept pages (how scripts work, hooks, context and effects, capabilities, delivery semantics, jobs and schedules, config and secrets, imports, endpoints, Elixir hooks), task pages (writing, testing, local development, deploying, git, scratchpad, debugging, limits) and a troubleshooting page. Recipes live in `docs/recipes/<slug>/README.md` (nested under the Scripts tab through its README link) with their script in a ```` ```ts title=script.ts ```` block: the owner's four examples and the identity verification guide (#122). The owner-examples job runs each owner test twice, against the example file and against the recipe's block (`packages/script-test/test/recipe.ts` extracts it), and `test/recipes.test.ts` tests the other recipes and fails when a recipe with a script block has no test. `check-snippets` maps `@ket/script-test` to its source and stubs `node:test`, so test snippets type-check.
- **Hosting tab (#613).** The index groups the pages as Concepts, Install, Operate and Reference. New: `hosting/how-ket-runs.md` (roles and what each needs from the host, the two listeners, stores and the data directory, the two secrets, boot, one node or a cluster), `hosting/configuration.md` (where a value comes from, secrets in files, stored instance settings, checking with `doctor` and `/_admin/config`), `hosting/upgrades.md` (per install type, going back), `hosting/docs.md` (raw `/docs`, the docs container through compose, the `[docs]` table, Helm and `docker run`, the proxy, public deploys and versions, the site's settings and switches, the agent's docs sources; alias `guides/self-hosting/docs.md`, the path #609 and #611 wrote to) and `hosting/troubleshooting.md`; `docker.md` is rewritten, and `setup-cli.md`, `kubernetes.md` and `operations.md` link the new pages. The `[docs]` table and the compose, Helm and proxy facts follow §13.3 and the #608/#609/#611 branches, written in parallel: the merge of #610 checks the `[docs]` section against `bill-keys.ts` and adds the keys to `docs/reference/bill-toml.md`.
- **Admin tab (#613).** The index groups the pages as Access, Instance, Connections and Privacy and compliance. New: `admin/access.md` (organizations, projects, environments, the callers, the role matrix of `Ket.Authz`, org-level permissions, grants, the check step by step, confirmations, who is an instance admin), `admin/members.md` (joining through SSO or `ket admin create`, `members.update`/`remove`, owner rules, required 2FA, lost passwords: there are no invitation or reset emails), `admin/keys.md` (every key kind with its limits, `keys.create` and the creator ceiling, grants, `ip_allow`, surfaces, expiry, check, rotate, revoke, usage and audit), `admin/environments.md` (projects, environment kinds and the six behaviour switches, protection, approval and deploy requests, environment maintenance), `admin/audit-log.md` (entries, filters, export, the daily checkpoint chain and `audit.verify`, sinks), `admin/instance-settings.md` (precedence, the storable settings by area linked to the env var reference, `instance.restart`, the vault, plugins, the analytics freeze, maintenance mode, the other Instance admin pages), `admin/docs-settings.md` (§14: the three sources, `source`/`version`, the four settings, `docs.mcp_test`, `docs.status`, refresh, bundles, permissions) and `admin/troubleshooting.md`. `docs-settings.md` follows the #611 branch, written in parallel: its Ops and `docs_*` settings are named in code spans, not linked, until #611 merges; the #612 dashboard page is not described.
- **Guides and reference (#613).** New guides: `analytics.md` (concepts), `insights.md`, `cohorts.md`, `feature-flags.md`, `experiments.md`, `ai-gateway.md`, `crashes.md` and `troubleshooting.md`; the existing guides lose their plan references. Hand-written reference pages `conventions.md` (what every App API call shares) and `kex.md` (the expression language). The prose of `errors.md`, `permissions.md` and `env-vars.md` lives in `Ket.MCP.ReferenceData` (`errors_guide`, `permissions_guide`, `env_guide`); env var meanings drop their plan citations there, `.env.example` keeps them.

## 7. Design system

Inspired by Mintlify's minimal docs, built on `apps/web/DESIGN.md` where it fits.

- **Structure.** Top bar 48 px: wordmark "Ket docs", tabs, search button (`⌘K`), version select, theme toggle, repo link. Left sidebar 260 px: the tab's groups from its README lists, collapsible, active item in `sidebar-accent` tone, no icons. Content column 720 px for prose, 1 120 px for reference pages (fields left, try-it right, sticky). Right "On this page" TOC (h2/h3) from 1 280 px. Prev/next links at the bottom. Footer one line.
- **Look.** DESIGN.md tokens (shared file, §4): neutral grays, one accent (indigo), hairline borders, **no shadows**, no gradients, no illustrations, no hero. Floating layers (search dialog, menus) use the popover surface plus a 1 px border.
- **Type.** Inter (opsz) and Geist Mono, self-hosted as in `apps/web`. DESIGN.md's 13 px dense body is for the app; prose here is 15/26 for reading, while chrome, nav, tables and badges stay at DESIGN.md's 13 px sizes and weights. Tabular numbers in tables. Code 13/20 Geist Mono.
- **Code.** Shiki at build with a CSS-variable theme mapped to the tokens, light and dark from one render. Copy button on hover and focus. Language label. Line highlights from `{1,3-5}` info strings.
- **Themes.** System preference, toggle stored per viewer (`localStorage` in try/catch, page works without it). Default dark = DESIGN.md's stone with indigo.
- **Motion.** Only the search dialog and menus (scale .96 + fade 140 ms from their trigger, DESIGN.md `popupMotion`); nothing on scroll, nothing with `prefers-reduced-motion`.
- **No useless text** (DESIGN.md rule): no page descriptions under titles beyond the page's own first paragraph, no "coming soon".
- **Responsive.** Unlike the dashboard (desktop only, OD-16), the site works at phone width: sidebar becomes a sheet under 1 024 px, try-it panels stack under the fields, 16 px gutters, no horizontal page scroll (tables scroll inside their box).
- **Accessibility.** WCAG 2.2 AA: skip link, landmarks, visible focus, keyboard-only search and try-it, labels on every input, contrast from the tokens. Pages work without JavaScript except search, try-it and copy buttons.
- **Screenshot review** before done: Playwright, light and dark, 390, 1 024 and 1 440 px, per DESIGN.md's process.

## 8. Mock and try-it engine

### 8.1 Principles

- Runs entirely in the browser in a dedicated Web Worker, loaded on the first panel opened. The page's CSP has `connect-src 'self'`; the worker makes no network request except loading its own chunks and spec files from the same origin.
- Built from the version's own `ket.json` and data files (§5.2), so the mock never drifts from the API it documents; `check:mock` (§16) runs every Op through it.
- Every panel shows "Mock" in its header next to a Reset button. Code samples show how to call a real instance with `<your-ket-url>` and `<ket_sk_...>` placeholders; they are never sent.

### 8.2 Spec and validation

`scripts/data.mjs` turns `ket.json` into a mock spec per tag: route templates, params, body and response schema ids, `x-ket-examples`, `x-ket-errors`, `x-ket-page`, `x-ket-confirm`, `x-ket-dry-run`, `x-ket-idempotent`, `x-ket-long-running`, `x-ket-scope`. Schemas are deduplicated and compiled with Ajv standalone into one ES module per tag, loaded lazily. A request that fails validation gets Ket's own `400 invalid_input` problem+json shape (RFC 9457, `type: "urn:ket:error:invalid_input"`, field errors in `details`).

### 8.3 Answers

In order:

1. **Stateful store.** Ops named `<resource>.list|get|create|update|delete` (and `*_list`, `*_get` forms) whose response carries a prefixed id act on an in-memory store per tab, seeded from the union of the Op examples' response objects, so a create shows up in the next list. Ids are valid TypeIDs with the resource's prefix (01 §4.2). Pagination follows `x-ket-page` (`limit`, `after`, `next`). The store persists in `sessionStorage` (try/catch) and Reset clears it.
2. **Matching example.** The `x-ket-examples` pair whose request matches best.
3. **Schema sample.** A deterministic sample (seeded by `operationId`): enums take their first value, formats and id patterns get valid values, arrays one item.

Behaviours the mock reproduces: `ket-request-id: req_...` header; auth (clearing the key gives `401 unauthenticated`; a key scoped to another env gives `403 forbidden`); `Idempotency-Key` replay for idempotent Ops (same key and body: same answer; other body: `409`); confirmation-required answers for `x-ket-confirm` Ops unless confirmed; dry-run diffs; long-running Ops answering a job that completes over a few simulated seconds; an error picker that returns any code of the Op's `x-ket-errors` exactly as documented; optional simulated latency.

### 8.4 REST panel

A form generated from the Op's params and body schema (typed inputs, enum selects, required marks, defaults prefilled from the first example, a JSON editor for nested bodies), a Send button, and the answer: status, headers, body as a collapsible JSON tree, time. Under it, the same request as code in tabs: curl, `@ket/api` (TypeScript), Python, Go and HTTPie, generated from the request, plus a "copy" per tab.

### 8.5 MCP panel

A JSON-RPC console: `tools/list` (with `?toolsets=` and `read_only` toggles to show filtering, 07 §4.4) and `tools/call` with an arguments form from the tool's input schema. The shim maps the tool to its Op, calls the mock engine and formats the result the way `Ket.MCP` does (text content and `structuredContent`; confirmation and error mapping per 07 §4.7 and §4.13), checked against golden responses exported from Ket's MCP tests into `docs/reference/data/mcp.json`. Under it, the client config snippets (Claude Code, Cursor, VS Code) with `<your-ket-url>/mcp`.

### 8.6 Script and hook runners

- Code area: a plain `<textarea>` with a highlighted read view (no editor dependency); prefilled from the page's example.
- Run: Sucrase strips TypeScript, the module runs in a Web Worker with the real script shim `runtime/script-api` built for the browser (#603). The shim's `BridgeEnv` interface (`call`, `batch`) is implemented by the mock engine: each bridge op maps to its Op through `hooks.json`'s `ops` table. `AsyncLocalStorage` gets a one-invocation browser shim **[verify]** that the shim needs nothing else from `node:*`.
- Hook pages pick a fixture ctx generated from the hook's `ctx_schema` and its examples (several fixtures per hook, e.g. a verified and an anonymous user); utils pages run in a minimal ctx.
- Output: the return value, effects (`{"t":"<family>.<snake_verb>","v":…}`), logs, bridge calls with their spans (the shim records them), and errors with the line. The worker is terminated after 2 s (the "script limits" message names the real deadline of the hook).
- The owner examples (`packages/script-types/examples`) and every recipe run here as they do in CI.

### 8.7 Webhook panel

Per event: the example payload (editable), a test secret (`whsec_` plus random, generated in the browser), "Sign" computing the Standard Webhooks headers with WebCrypto HMAC-SHA256, and "Verify" taking pasted headers, body and secret and showing each check (timestamp tolerance, signature match). Verification code in Node, Python and Go next to it. Test vectors are shared with `Ket.Webhooks.Verify`'s tests (one fixture file), so the panel and the server agree.

### 8.8 `bill.toml` and env panels

- `bill.toml`: an editor prefilled with the reference example; Validate runs `packages/setup-cli/src/toml.ts` and the bill validation bundled for the browser (errors with line, column and key, exit-2 messages as the CLI prints them); "Show Docker commands" runs the pure `planInstall` of `plan.ts` and prints the `docker` commands `ket-setup --bill … --dry-run` would run, secrets shown as `<from secrets volume>`.
- Env vars: paste a `.env`; each line is checked against `docs/reference/data/config.json` (unknown var, wrong type, value not in enum, secret in plain env flagged) and the effective configuration is listed with defaults filled in.

### 8.9 As built (Milestone F, #602)

- **Files.** `apps/docs/app/mock/`: `build.ts` (ket.json → `index.json`, `spec/<tag>.json`, `validators/<module>.js`, `mcp/<toolset>.json` under `.data/<version>/mock/`, written by `scripts/data.mjs`), `engine.ts`, `store.ts`, `sample.ts`, `ids.ts`, `mcp.ts`, `fields.ts`, `request.ts`, `worker.ts` and `client.ts`; the panel is `app/tryit/panel.tsx` with `samples.ts`. The worker reaches the data through `import.meta.glob` over `.data/*/mock/`, so every file is a lazy same-origin chunk of the build (`assets/mock-*`, validators `assets/mock-v-*`); Vite builds the worker as an ES module (`worker.format: "es"`). The layout's `<meta>` CSP is `connect-src 'self'`; it does not reach the worker, which takes its CSP from its own response: the hosting headers of §12 (#607) cover `assets/*`.
- **Validators.** Ajv 8.20.0 standalone, one module per tag split by gzip size (`<tag>.<n>` past 56 KB gz; `ai` and `insights` have two), with `messages: false`, `useDefaults`, `allErrors` and regex-only formats; Ajv's runtime helpers are inlined so no module imports Ajv. OpenAPI 3.0 schemas are normalized first (`nullable`, boolean `exclusiveMinimum`/`exclusiveMaximum`, refs to `$defs`; `x-*`, `example` and binary formats dropped); a nullable field is not required. Messages come from the keyword (`must be <= 200`, `is required`).
- **Store.** A resource is the `<resource>.<verb>` group of a tag with at least two of list/get/create/update/delete; its scope is the list or create path params. Example entities are keyed by id plus key/slug/name (examples reuse one id for different objects) and a later duplicate id gets its own stable TypeID. A get answering an object without an id makes a settings-like singleton. Cursors are the last item's id. A long-running create stores its entity in its pending status, which turns into the terminal value of the get schema's status enum 3 s (`JOB_MS`) later, seen on the next read. Answers are fitted to the response schema, so internal keys and fields a summary list lacks never show.
- **Keys and confirm.** The REST panel offers `ket_sk_mock` (the default environment), `ket_sk_mock_other_env` (another environment: `403 forbidden` on env-scoped Ops) and `ket_pat_mock` (a member); no key gives `401`. A secret key gets `403` on org-scoped Ops. The confirm gate applies to model actors only, as on the server: MCP `tools/call` needs an approval when the Op's confirm is `always`, its risk is destructive, egress or irreversible, or it is production-scoped (not environment-scoped) with risk write or confirm `production`; REST calls by keys and members are not gated. The confirmation flow is path C: a `prp_` proposal with `<your-ket-url>/approve/<id>`, the panel's Approve or Reject, then the retry with `confirmation_id`.
- **Panels.** On reference pages REST and MCP are tabs of one panel in the right column (≥ 1 280 px, sticky; above the fields when narrower) rather than side by side; at ≥ 1 280 px a reference page's panel starts open (which starts the worker), narrower it waits for the opener. A form with more than three optional fields folds them under "Optional". Toolset pages open the MCP console with the toolset's tools. A guide's `tryit op=` fence opens the REST panel prefilled with the fence body (`docs/guides/exporting.md` has one). Options hold the key, the error picker, the latency and an `Idempotency-Key`. The MCP console answers `tools/list` (toolsets, read-only), `tools/call`, `resources/list`, `resources/read` (`ket://projects`, `ket://env/{id}/flags`), templates, prompts and completion in both protocol eras. State lives in the worker and is saved to `sessionStorage` (`ket-docs:mock:<version>`, try/catch) after every write; Reset clears it.
- **Checks.** `pnpm --filter @ket/docs check:mock` (`scripts/check-mock.mjs`) sends every Op's examples (or one sample input) through a fresh engine with the shipped standalone validators and validates each answer against the response schema with a full Ajv: 1185 Ops, 1233 calls, 100 % at #602; it runs in the `docs-site` job after the build. `test/mock.test.ts` covers routing over the real `ket.json`, the problem shape, store, pagination, idempotency, confirm, dry run, long-running Ops, the error picker, determinism, the MCP goldens and the code samples; `e2e/tryit.spec.ts` opens a panel of each kind and fails on any request off the origin. `check:size` also checks the try-it core (panel and worker, ≤ 120 KB gz; 18 KB at #602) and each validator chunk (≤ 60 KB gz; largest 33 KB); the site's own budgets were already over before #602 (§5.5, #614).

### 8.10 As built (Milestone F, #603)

- **Runner.** `apps/docs/app/runner/`: `core.ts` strips TypeScript with Sucrase 3.35.1 (`typescript` and `imports` transforms, lines kept), evaluates the module as an async function body and invokes it through the real shim's `KetEntrypoint` (`runtime/script-api`); `worker.ts` runs it in a fresh module worker per run, without `XMLHttpRequest`, `WebSocket`, `EventSource` and `importScripts`; `client.ts` terminates the worker after 2 s and says so with the hook's real deadline. The `BridgeEnv` is not a new op-to-Op table but the bridge emulator `ket dev` and `@ket/script-test` already use (`packages/cli/src/local/emulator.ts`, over a mocked world: config, secrets, models, clients, connectors, fetch mocks, User Store, ops); a bridge op it does not emulate but the API has goes to the page's docs mock engine (`app/mock/bridge-op.ts`), so scripts and the REST panels share one store. A script's `fetch` is a mocked `net.fetch`; an unmatched URL answers 200 and is recorded. The verified `node:*` surface: `node:async_hooks` (one-invocation `AsyncLocalStorage`), `node:crypto` (`createHash("sha256")`, a pure SHA-256), `node:net`/`node:dns/promises` (stubs for the emulator's egress checks), `cloudflare:workers` and the global `Buffer` (base64, hex, UTF-8); the Vite and Vitest plugin `app/runner/shims/plugin.ts` maps them only for imports from `runtime/script-api/src` and `packages/cli/src/local`. The worker evaluates code, so #607's CSP must allow `'unsafe-eval'` for workers (`worker-src 'self'` plus script eval in the worker). The runner worker and its chunks are `assets/runner-*` (64 KB gz at #603, budget 250 KB in `check:size`).
- **Modes.** A `data-hook` slot (hooks page, one after each family's example) runs `hook` mode; a `tryit hook=<hook id>` fence and a `data-script` slot (script globals page, after each global's example; client SDK snippets get none) run `auto`: `hook` when the module registers hooks, else the code runs once as a scratch invocation (03 §22). A slot whose example file or hook family has a preset opens that whole example with its fixtures instead of the page's excerpt. Errors carry the line and column of the reader's code (the engine's `new Function` header lines measured once); effects outside the family's `effects_allowed` give `effect rejected`.
- **Fixtures and presets.** Fixtures come from `@ket/script-test`'s `forHook` (`packages/cli/src/local/fixtures.ts`) for the family's `ctx_schema`: Default, Unverified user, Anonymous user, No user; a keyed event hook sees its own event name. Presets with expectations live next to their scripts: `packages/script-types/examples/tryit.json` (owner examples 1–4) and `docs/recipes/<slug>/tryit.json` (none yet), `{ "<file>": { hook, world, fixtures: [{ name, ctx, expect }] } }`, with `"$ago:2h"` / `"$ago-iso:3d"` relative times; `expect` names a partial result, effects, triggered events, fetches, bridge ops and User Store values. `test/tryit.test.ts` runs every preset fixture and checks its expectations.
- **Panels.** `app/tryit/script.tsx` (tabs Code, Context, Mocks; output tabs Result, Effects, Events, Logs, Bridge with each span's start and duration, Fetches, User Store), `webhook.tsx` (Sign, Verify, Code), `bill.tsx` (Check, Docker), `env.tsx` (Check, Effective); all lazy chunks, loaded with the first panel of their kind. Their data is `.data/<version>/tryit/{hooks,examples,config,webhooks}.json` (`app/tryit/build.ts`, written by `scripts/data.mjs`).
- **Webhooks.** `app/tryit/webhook-sig.ts` signs and verifies with WebCrypto; `server/test/fixtures/webhooks/standard_webhooks.json` (the Standard Webhooks reference vector, a Ket delivery, a 24-byte key with a non-ASCII body, an empty body, a rotation header and 11 verify cases) is read by `server/test/ket/webhooks/signing_test.exs` and `test/tryit.test.ts`. The signed body is the event's example wrapped in the envelope of `webhook-events.json`.
- **`bill.toml`.** `app/tryit/bill-check.ts` calls `fromBill` and `planInstall` of `packages/setup-cli` as they are; `plan.ts` now holds `billHeader` and `planLines`, which `ket-setup --bill … --dry-run` prints too, so the panel's lines and messages equal the CLI's (secrets go on stdin and show as `# stdin: secret, not shown`, not `<from secrets volume>`); a test compares both on the CLI's fixture and broken variants. The page's example names `ghcr.io/<owner>/ket`, so the panel starts from `ket-setup`'s default repository.
- **Env.** `app/tryit/env-check.ts` checks each line against `config.json` with `Ket.Config`'s messages (`must be an integer port between 0 and 65535`), flags unknown `KET_*` names with the closest known one, secrets in plain env, repeated names and required variables, including the catalog's conditional ones (`when KET_ANALYTICS_DB=clickhouse`); a secret counts as set when `KET_SECRETS_DIR` is. Other services' variables in a shared `.env` pass.

## 9. Search

- **Index.** Built per version at step 2 with MiniSearch: one document per heading section (≤ 400 words) of prose pages, and one per reference entry (Op: name, summary, path, MCP tool name, parameter names; util and hook: id and signature; event; env var; bill key). Fields `title`, `headings`, `body`, `kind`, `tab`; stored `path`, `anchor`, `title`, snippet source. Serialized and gzipped; budget ≤ 600 KB gz per version (§16).
- **UI.** `⌘K` or `/` opens the dialog (focus in the input); the index loads on first open (prefetched on hover or focus of the search button). Results grouped by kind with the tab as a chip; filters by tab and kind; arrows and Enter; recent searches per viewer. An "Ask AI" row opens the open-in-AI targets (§10.4) with the query.
- **No-JS and API.** `GET <base>/api/search?q=&version=&tab=&kind=&limit=` answers JSON from the same index in the server or function; the search page works without JavaScript through it.

### 9.1 As built (Milestone F, #604)

- **Files.** `app/content/search-index.ts` makes the documents from the built pages and the reference data (`config.json` and `bill.json` join `loadReference`); `app/content/search.ts` holds the MiniSearch options used at build and load, `runSearch` and `parseQuery`. `writeSite` writes `.data/<version>/search.json`; `scripts/data.mjs` copies it to `public/_search/<version>.json`, the file the dialog fetches on every target. The real tree gives 2 526 documents, 1.7 MB, about 360 KB gz.
- **Documents.** Prose pages split at their rendered `h2`/`h3` ids (the page top is its own document; an `h3` carries its `h2` as context). The API tag pages, MCP toolsets and the hook, event, globals and env var pages are one summary document each (toolsets and tags list their Ops as headings); their entries are separate documents with the page's own anchors (`<hook id>`, `<event type>`, `<global>` and `<global>.<member>`, the env var name in lower case, `<table|top>-<key>` for `bill.toml`), or the page top when the page does not render one. `hidden` pages are left out. Kinds: `page`, `op`, `toolset`, `util`, `hook`, `event`, `env`, `bill`.
- **Ranking.** Terms split on punctuation and symbols (`flags.list` → `flags`, `list`); every term must match (prefix, fuzzy 0.2 on terms over four letters), else any term; title ×4, headings ×1.5, prose ×1.5 (the short Op entries otherwise crowd out guides). An exact title comes first, then, for an identifier-like query (`.`, `_`, `$` or capitals), titles starting with it.
- **Routes.** `api/search` answers `{query, version, results: [{path, anchor, title, page, kind, tab, snippet, score, url}]}` (`limit` 1–50, default 10; `kind` one of the kinds; `version` a sibling `.data/<version>/`, else `404`); bad parameters answer Ket's `400 invalid_input` problem with one entry per field in `details`. `<base>/search?q=&tab=&kind=` is the no-JS page (a GET form, up to 50 hits); the header's search button is a link to it, so it works without JavaScript. Both routes are left out on the `static` target, where the dialog alone searches. The `SEARCH` switch hides the button and answers `404` on both routes.
- **Dialog.** A native `<dialog>` with an ARIA combobox and listbox; `⌘K`/`Ctrl K` toggles, `/` opens when not typing, Esc closes, arrows wrap, Enter opens the hit (and remembers the query: six recent searches in `localStorage`, shown on an empty query, with Clear). Tab and kind filters are two selects under the input. "Ask AI" rows (ChatGPT, Claude) appear once the index has answered, while `OPEN_IN` is on; their prompt names `<public url or origin><base>/llms.txt`; #605 verifies the query parameters and adds `DOCS_OPEN_IN`.

## 10. Docs MCP, `llms.txt`, markdown twins

### 10.1 The site's MCP server

- `POST <base>/mcp`: Streamable HTTP, stateless, JSON responses only (every tool answers in milliseconds; no SSE, no session id); `GET` answers `405`. Protocol versions: the same set `Ket.MCP` accepts (07 §4.3).
- **Same tool names and shapes as an instance's docs profile**, so the agent's remote client works against either (§14.2):

| Tool | Arguments | Result |
|---|---|---|
| `docs_search` | `query`, `limit` (8), `version`, `tab`, `kind` | `[{path, title, snippet, score, url}]` |
| `docs_read` | `path`, `section`, `version` | the page markdown (or one section) |
| `docs_sections` | `path` (a folder or tab; root when absent), `version` | the nav tree: `[{path, title, description, children}]` |
| `docs_script_api` | `symbol`, `version` | the symbol's declaration and JSDoc |
| `ops_describe` | `name`, `version` | the Op's metadata, fields and examples (read-only) |

- Resources: `ket://docs/llms.txt` and the template `ket://docs/{+path}`, as on instances.
- No auth (public docs). Rate limits: the platform's on static hosts; 10 req/s per IP in the Docker server (as `KET_MCP_PUBLIC_DOCS`).
- Instances get `docs_sections` too (#611), so the instance profile and the site expose the same five tools.

### 10.2 `llms.txt`

Per version (llmstxt.org): `<base>/llms.txt` (H1, a blockquote summary, one `##` section per tab listing `- [Title](<url>.md): description`, references under `## Optional`), `<base>/llms-full.txt` (all prose concatenated), `<base>/<tab>/llms-full.txt`, and `<base>/reference/api/<tag>/llms-full.txt` per API tag. `llms-full.txt` ≤ 5 MB; generated references are only in the per-tag files. The same generator writes the bundle's `llms.txt` (§14.3), replacing `Ket.Docs.llms_txt/0`'s fallback when a bundle is active.

### 10.3 Markdown twins

Every page answers `<url>.md` as `text/markdown; charset=utf-8`: the source markdown with relative links rewritten to absolute site URLs, plus, for reference pages, the examples appended as fenced blocks. `Accept: text/markdown` on a page URL answers the twin too.

### 10.4 Copy and open in AI

- "Copy page" copies the twin to the clipboard; a menu offers "Copy link to markdown" and "View as markdown".
- "Open in" targets (switchable list, `DOCS_OPEN_IN`): ChatGPT and Claude by default (Perplexity and others addable); each opens a new tab with a prompt naming the page's `.md` URL **[verify]** the query parameter of each target in #605. On a site whose `DOCS_PUBLIC=false` (Docker behind an instance, not reachable by the AI service) the button copies the markdown and opens the target with a "paste the page" prompt instead.
- "Connect to MCP" copies client configs for the site's `/mcp`.

### 10.5 As built (Milestone F, #605)

- **MCP.** `app/mcp/server.ts` is the protocol (pure; the route `app/routes/mcp.ts` passes the body and a source over `.data/<version>/`). Eras as `Ket.MCP`: `2026-07-28` by `_meta` or the `MCP-Protocol-Version` header (results typed `complete` and carrying `_meta` serverInfo, lists `ttlMs` 300 000 and `cacheScope: public`), `initialize` and the 2025 versions in compat; other versions `-32022`; unknown methods, tools and non-requests answer as the goldens do. `serverInfo` is `ket-docs` with the build's version. Tools take `version` (a sibling `.data/<version>/`); `docs_search` also `tab` and `kind`, and answers `{results: [{path, section, title, page, kind, snippet, score, url}]}` (`section` the anchor for `docs_read`); `docs_read` takes site paths, `docs/<path>.md` file paths and aliases, `section` by GitHub anchor, `Ket.Docs` slug or heading text, and answers `{path, title, markdown, url}` from the markdown twin (`llms.txt` too); `docs_sections` answers `{path, sections}` two levels deep with `more` on deeper entries; `docs_script_api` reads `script-api.json` (globals, interfaces with their `extends`, member paths such as `utils.kv.get`, bare member names); `ops_describe` answers `Ket.Ops.Meta.Describe`'s shape from `.data/<version>/ops.json` (every MCP tool of `mcp.json` with the Op's examples and confirm policy). Arguments are checked against the tools' input schemas (`invalid_input` with one entry per field). Also `resources/read` of `ket://docs/llms.txt` and `ket://docs/<path>`, `completion/complete` of the template's `path`, an empty `prompts/list`. Transport: JSON answers only, `GET` `405`, notifications `202`, batches and bodies over 64 KB refused, open CORS (public docs, no auth). The per-IP limit is a token bucket keyed by the `X-Forwarded-For` entry `DOCS_MCP_PROXY_HOPS` from the end (default 1: Ket's proxy or the Ingress adds it; `0` trusts no header, one shared bucket), `DOCS_MCP_RATE_LIMIT` (default 10, `0` off); at most 10 000 keys, full buckets swept at most once a second, oldest keys dropped past the cap. `MCP` switch off: `404`.
- **llms.** `app/content/llms.ts` writes `.data/<version>/llms/`: `llms.txt` (home title and description, one `##` per tab listing its prose pages' twins, a `## More` of pages outside the tabs, `## Optional` with the generated references and one `API: <tag>` line per tag pointing at its `llms-full.txt`), `llms-full.txt` (every prose page's twin after a `<!-- source: <url> -->` line), `<tab>/llms-full.txt` and `reference/api/<tag>/llms-full.txt`; `site.json` lists them (`llms`) and the page route's middleware serves them (`LLMS` switch); static targets prerender them. `check:size` holds `llms-full.txt` to 5 MB.
- **Buttons.** `app/components/page-actions.tsx`: a "Copy page" split button floated beside the H1 (`c` copies; ClipboardItem with a promise so Safari keeps the gesture) and a menu: View as markdown, Copy markdown link, Open in each `DOCS_OPEN_IN` target, Connect to MCP (a dialog with the URL and the Claude Code, Cursor/Claude Desktop and VS Code configs). Query parameters: ChatGPT `https://chatgpt.com/?hints=search&q=`, Claude `https://claude.ai/new?q=`, Perplexity `https://www.perplexity.ai/search/new?q=`, Grok `https://grok.com/?q=` (the targets' documented prefill links; not called in tests, which stub both hosts); `DOCS_OPEN_IN` also takes `Name=https://…?q=`. `DOCS_PUBLIC` (default off on `docker`, on for the other targets) picks the prompt: the twin's URL, else the page is copied first and the prompt asks the reader to paste it; the search dialog's "Ask AI" sends the question alone then. Needs JavaScript and `MARKDOWN`; `COPY`, `OPEN_IN` and `MCP` each hide their controls.
- **Checks.** `check:mcp` (CI `docs-site`) runs `@modelcontextprotocol/client` 2.4.0 against `build/server` on port 0 through `createRequestListener`, in both eras; Vitest covers the protocol against the fixture site; e2e covers the routes, the llms links and the buttons.

## 11. Versioning, edit links, other metadata

### 11.1 Versions

- A version is a release line `x.y`. Its content comes from the head of branch `release/x.y` when it exists (so docs fixes after a release reach that line), else from the newest tag `vx.y.z`. `next` is `master` (public builds only, off by default).
- `scripts/versions.mjs` lists them with `git for-each-ref` and writes `versions.json` (`[{version, ref, commit, date, latest}]`). The kept set (`DOCS_VERSIONS`): `all-current-major` (default: every minor of the current major plus the last minor of each earlier major), `latest`, or a list. A shallow clone (git-connected host builds) builds the checkout only and logs it.
- URLs: latest at `<base>/<path>`; others at `<base>/v/<x.y>/<path>`; `next` at `<base>/next/<path>`. The select keeps the path and falls back to the version's home when the page does not exist there. Older versions show a one-line banner with the latest version and a link. `rel=canonical` points at the latest.
- The renderer is the current one for every version; the pipeline tolerates missing data files, so a version that predates a data file renders without the panels that need it.
- Search, `llms.txt`, the MCP server and bundles are per version (`version` argument; default latest).
- The Docker image of release `x.y.z` holds its own line only (§12.3), with the version select linking to the public site when `DOCS_PUBLIC_URL` is set.

This supersedes OD-78 ("latest only") for the site; instances still bundle their own version only.

### 11.2 Last updated

The date of the newest commit touching the page in that version (from `git log` at build; absent on shallow builds).

### 11.3 Edit links

`DOCS_EDIT_URL` is a template like `https://github.com/<owner>/ket/edit/{ref}/{path}`. Hand-written pages link to their file on the version's branch. Generated pages read their `<!-- generated by … from … -->` first line and link to the source instead (the Op module, `index.d.ts`, `hooks.json`, `bill.ts`) with the command that regenerates the page. No template set: no edit links.

### 11.4 As built (Milestone F, #606)

- **Files.** `app/content/versions.ts` (pure: release lines from refs, the `DOCS_VERSIONS` set, the manifest, URL splitting), `app/content/versions-git.ts` (`git for-each-ref`, `git archive` piped to `tar -x` into `.versions/<key>/`, one `git log --name-only` per version for dates, the Op modules), `app/content/build-data.ts` (steps 1 and 2 for every version; `scripts/data.mjs` calls it), `scripts/versions.mjs` prints the set. A version's data lives in `.data/<key>/` with key `latest` for the newest line, `x.y` for older lines and `next`; `.data/versions.json` is the manifest (`{version, key, prefix, ref, commit, date, latest, checkout}`), and the API's `version` takes a key or a label.
- **Which tree.** A version whose commit is `HEAD` builds from the working tree; the others from `git archive` of `docs/`, `ket.json`, `hooks.json` and the Op modules, with links outside `docs/` checked against `git ls-tree`. Without release lines, in a shallow clone or without git, the working tree is the only, latest version. Added tokens: `all`, `next` (with `DOCS_NEXT_REF`, default `master`) and `checkout` (the working tree only, for local and CI builds once tags exist); `DOCS_VERSION` labels a checkout-only build. An archived version's broken links are warnings, not failures: its content is released.
- **UI.** The version select is a `<details>` menu (works without JavaScript) in the header, shown when more than one version is built; each entry links to the same page in that version or its home. Older versions and `next` show a one-line banner ("Docs for 1.0 · Latest: 1.2") and `rel=canonical` to the latest. The page footer holds "Edit this page" (generated pages: "Edit source" plus "Generated by `<command>`"; the Op module is found by its `name:` line, Ket modules map to their file, else the generator's own file) and "Updated <date>". Links, search hits and the no-JS search page (`?version=`) stay inside the version.
- **Other routes.** `<base>/sitemap.xml` (latest version, `lastmod` from the dates; origin `DOCS_PUBLIC_URL`, else the request's) and `<base>/robots.txt` (`DOCS_PUBLIC=false` disallows all) are resource routes, prerendered on static targets. The 404 lists up to six similar pages: aliases ending like the missing path, then search hits for its last segment, then for all its words. Aliases of every version are written to `public/_redirects` (Pages and Netlify) and `.data/redirects.json` for the #607 writers.
- **Per version.** Search is per version here; `llms.txt` and the MCP read the same `.data/<key>/` directories once #605 merges (its store already takes a `version`). A static target's `404.html` and the Docker image's link to the public site are #607 and #608.
- **Tests.** `test/versions.test.ts` builds a fixture repository with three release lines plus `next` (`test/fixtures/versions-repo.ts`) and a shallow clone of it; `e2e/versions.spec.ts` (project `versions`, also in CI's `docs-site` job) checks the select, banner, canonical, redirects, twins, search, edit links, dates, sitemap and 404 against a build of it.

## 12. Build targets and deploys

### 12.1 Targets

`DOCS_TARGET` selects the server build and adapter; `DOCS_BASE` the base path (`/docs` default, `/` for a public domain).

| Target | Pages | Dynamic routes (`mcp`, `api/search`) | Output |
|---|---|---|---|
| `static` | prerendered | none (MCP and no-JS search off) | `build/client` for any static host |
| `cloudflare` | prerendered, served by Pages | Pages Function `functions/[[path]].ts` with `createPagesFunctionHandler`; `_routes.json` includes only the dynamic routes, so pages never invoke the function | `build/client` + `functions/` |
| `netlify` | prerendered | `@netlify/vite-plugin-react-router` function | the plugin's output |
| `vercel` | prerendered, static | one Node.js function | `.vercel/output` (§12.2) |
| `docker` | prerendered, served by the Node server | in-process | `build/` for `react-router-serve` |

Headers (Pages `_headers`, Netlify `netlify.toml`, Vercel `config.json`, the Docker server): hashed assets `immutable`, HTML and `.md` 5 minutes, `.md` as `text/markdown; charset=utf-8`, `.txt` as `text/plain`, CSP (`default-src 'self'`, `connect-src 'self'`, `frame-ancestors 'self'`), `X-Content-Type-Options: nosniff`.

### 12.2 Vercel writer

`adapters/vercel.ts`, run from `buildEnd`, writes Build Output API v3: `.vercel/output/static` from `build/client`, `functions/docs-api.func` (Node.js runtime, `.vc-config.json`, the server build wrapped with `@react-router/node`'s request handler), and `config.json` routes (filesystem first, then the dynamic routes to the function, then the 404 page). `shortcut: own writer because @vercel/react-router 1.3.7 peers React Router 7; switch to the preset once it supports 8.x.` The output is checked against the Build Output API schema in CI.

### 12.3 Docker image `ghcr.io/<org>/ket-docs`

- `deploy/docker/docs.Dockerfile`: build stage `node:24.22.3-bookworm-slim` with pnpm 10.34.9 (`DOCS_TARGET=docker`, `DOCS_BASE=/docs`, `DOCS_VERSIONS` = the release's own line); run stage `node:24.22.3-bookworm-slim` as a non-root user, `react-router-serve build/server/index.js` on port 3000, read-only root filesystem, `HEALTHCHECK` on `/docs/_health`. Multi-arch amd64 and arm64. Budget ≤ 150 MB compressed.
- Tag = the Ket release tag; built and pushed only by the manual release workflow that builds `ghcr.io/<org>/ket` (R-25), as a second job. CI builds the `docker` target and runs `react-router-serve` from it without Docker (§17).
- Runtime env (read by the server and `_config.js`): the feature switches of §12.4, `DOCS_PUBLIC_URL`, `DOCS_PUBLIC` (default `false` in the image), `DOCS_EDIT_URL`, `PORT`.
- compose: profile `docs` adds service `ket-docs` and sets `KET_DOCS_UPSTREAM=http://ket-docs:3000` on Ket. Helm: `docs.enabled` adds a Deployment and Service; the Ingress sends `/docs` straight to it, and Ket's `KET_DOCS_UPSTREAM` points at the Service for the agent (§14).

**As built (Milestone F, #608).**

- **Image.** `deploy/docker/docs.Dockerfile` installs `@ket/docs...` from the lockfile, builds with `DOCS_VERSIONS=checkout` and `DOCS_VERSION` = the build arg (the context has no `.git`, so the image's line is the checkout), then `pnpm deploy --prod --legacy` plus `build/` and `.data/` make the runtime layout; the run stage is the `node` user (uid 1000), `NODE_ENV=production`, `DOCS_PUBLIC=false`, a `node -e fetch(...)` `HEALTHCHECK` (no curl in the slim image). `docs.Dockerfile.dockerignore` (BuildKit's per-Dockerfile ignore file) keeps `docs/plan`, which `/.dockerignore` drops for the Ket image, because the docs link into it.
- **Workflow.** The manual `ci` workflow's `docs-image` job runs with `jobs=image` (beside the Ket image) or `jobs=docs-image`: amd64 build, Trivy, the compressed-size budget (`docker save | gzip`, ≤ 150 MB), a read-only smoke (`--read-only --tmpfs /tmp`, healthy, non-root uid, `_health`, a twin, `_config.js`), SBOM, then the amd64 and arm64 push with the Ket image's tags. Input `docs_version` (else `x.y` of a `v` tag) names the line.
- **Without Docker.** `check:serve [dir]` runs `react-router-serve` from the build or from the image layout (CI's `docs-site` job passes `pnpm deploy --prod` output, so production dependencies alone must serve) and checks health, a page and its hashed asset (`immutable`), a twin, `_config.js` from the runtime env, the public-site link and that nothing below the app directory was written (read-only root).
- **Compose.** The `docs` profile needs two lines in `.env` (`COMPOSE_PROFILES=docs`, `KET_DOCS_UPSTREAM=http://ket-docs:3000`): compose cannot set a variable on Ket from an active profile, and a blank `KET_DOCS_UPSTREAM` is unset. The service is read-only with a tmpfs `/tmp`, no published port, `DOCS_MEMORY` (256m) and `DOCS_PUBLIC_URL` = `KET_PUBLIC_URL`. `deploy/compose/check.mjs` (CI job `compose`) renders `docker compose config` with and without the profile.
- **Helm.** `docs.*` values (image defaulting to `<image.repository>-docs` and Ket's tag, replicas, resources, `publicUrl`, `editUrl`, `versionsUrl`, `features`); the pods carry `app.kubernetes.io/name: ket-docs` so no Ket Service, PDB or NetworkPolicy selects them; probes on `/docs/_health`; read-only root with an `emptyDir` `/tmp`. `check.mjs` renders a `docs` value set.
- **Added: `DOCS_VERSIONS_URL`.** A one-version build (the image) with it set shows the version select with its own line and "All versions", the same page on that site (§11.1's link to the public site; `DOCS_PUBLIC_URL` stays the origin this copy is served from).
- **Security headers.** The root route's middleware sets CSP, `nosniff` and `Referrer-Policy` (`app/security.ts`) on every server response, so the image and the function targets send them; `check:serve` asserts them on a page, a twin and `_config.js`. `react-router-serve` already sends `immutable` for hashed assets.
- **Repo links.** The `docs-image` job passes `DOCS_REPO_URL` (the repository) and `DOCS_REF` (the commit) as build args, so repo links outside `docs/` and edit links point at the image's source.
- **Ingress trade-off.** With `docs.enabled` the Ingress sends `/docs` straight to the docs pods (§12.3), so they receive the dashboard's cookies (§13.2's stripping applies only to the path through Ket) and a down docs Deployment answers 503 instead of Ket's bundled `.md` fallback. Accepted: the pods are first-party, log no headers (`morgan tiny`) and store nothing; drop the Ingress rule to route `/docs` through Ket instead.

### 12.4 Feature switches

One mechanism for every target: `<base>/_config.js` sets `window.__KET_DOCS__` and `data-f-*` attributes on `<html>` before the body paints (a blocking 1 KB script in `<head>`, so nothing flickers); CSS hides switched-off controls. Static targets prerender it from the build env; the Docker server renders it from its env at request time. Server routes check the same switches.

| Switch (`DOCS_FEATURE_<NAME>`) | Default | Effect |
|---|---|---|
| `SEARCH` | on | search dialog, index, `api/search` |
| `MCP` | on | `<base>/mcp` (off on `static`) |
| `LLMS` | on | `llms.txt` and `llms-full.txt` files |
| `MARKDOWN` | on | `.md` twins and `Accept: text/markdown` |
| `COPY` | on | copy-page menu |
| `OPEN_IN` | on | open-in-AI targets (`DOCS_OPEN_IN` list) |
| `TRY_IT` | on | every try-it panel |
| `VERSIONS` | on | version select and other versions' pages |
| `EDIT` | on when `DOCS_EDIT_URL` is set | edit links |
| `LAST_UPDATED` | on | last-updated dates |
| `BUNDLES` | on | `<base>/bundles/` for instance refresh (§14.3) |
| `FEEDBACK` | off | "Was this helpful?" sent to a Ket instance (§15) |
| `ANALYTICS` | off | pageviews to a Ket instance (§15) |

Build-only switches (`VERSIONS`, `BUNDLES`) also skip the work at build when off.

### 12.5 Deploy workflow

`.github/workflows/docs-deploy.yml`, `workflow_dispatch` only, inputs: targets (`cloudflare`, `netlify`, `vercel`), `DOCS_BASE`, public URL, versions. It fetches full history (so all versions build), builds each target and deploys the prebuilt output (`wrangler pages deploy`, `netlify deploy --prebuilt`, `vercel deploy --prebuilt`) with tokens from repo secrets. Git-connected host builds (each host's own CI on push) also work and build the latest version only. No deploy runs in PR CI.

### 12.6 As built (Milestone F, #607)

- **Adapters.** `react-router.config.ts`'s `buildEnd` runs `adapters/index.ts` for every target but `docker`. `adapters/layout.ts` moves the client root (assets, `public/` copies) below the base so each file sits at its URL path, keeps the host files (`_redirects`, `_headers`, `_routes.json`, `404.html`) at the root, turns the prerendered `<base>/_404` route (static targets only; prerendering needs a 200) into `404.html`, and writes the markdown twins and llms files of every version straight from `.data/` (prerendering them as page routes would also request `.data` files the middleware does not answer). `ssr` stays on for `static` too (route `headers` and the `_health` loader are invalid with it off); only `build/client` is published. Non-docker targets use `routeDiscovery: initial`, since hosts route nothing but the dynamic paths to a function.
- **Cloudflare Pages.** `functions/[[path]].ts` (`createPagesFunctionHandler` from `@react-router/cloudflare` 8.5.3, with `@cloudflare/workers-types` 4.20260702.1, the last 4.x, as its peer) plus `wrangler.toml` (`nodejs_compat`); `future.unstable_enableNodeReadableStream` selects React Router's web entry (`renderToReadableStream`) for this target only. Workers have no files, so the adapter copies `.data` to `<base>/_data/` and the function sets the `ASSETS` binding where `store.server.ts` reads through it; `_routes.json` includes only `mcp`, `api/search`, `search`.
- **Netlify.** `@netlify/vite-plugin-react-router` 4.0.0 works with 8.5.3 (its changelog adds React Router 8; `check:targets` runs its function): it writes `.netlify/v1/functions/react-router-server.mjs` (`/*`, `preferStatic`); `netlify.toml` bundles `.data` (`included_files`, `node_bundler = "nft"`) and the store finds `.data/latest` above the server build. No own writer needed.
- **Vercel.** `adapters/vercel.ts`: `static/` from the laid-out client (no `_redirects`), one function `_ket-docs-api.func` (`nodejs24.x`, `adapters/vercel-entry.mjs` bundled by Vite with `ssr.noExternal`, plus a copy of `.data`), `config.json` with the aliases as 301 routes, header routes, `filesystem`, the dynamic paths rewritten to the function with the original path in `__ket_path`, then `404.html`, and `overrides` mapping every `index.html` to its clean path.
- **Headers.** `_headers` (Pages and Netlify): CSP with `script-src 'self' 'unsafe-inline' 'unsafe-eval'` (React Router's hydration data is an inline script; the try-it script runner evaluates code in a worker), `img-src 'self' data: https:`, `nosniff`, `Referrer-Policy`, hashed assets immutable; HTML keeps the hosts' revalidating default (both hosts join headers of overlapping rules, so no 5-minute rule). Vercel also sets `.md` and `.txt` types. Hosts skip their header files for function responses, so the root middleware (`app/security.ts`) adds the same headers to every server response (Docker and the three functions); `check:targets` checks them on `api/search`.
- **`check:targets`.** `scripts/check-targets.mjs` builds the four targets one after the other (data once) and checks layout, host files, the Build Output API v3 shape, Pages limits (20 000 files, 100 route rules, 2 000 redirects) and runs each function in Node: Pages' server build through a fake `ASSETS` binding, the Netlify function as Netlify calls it, the Vercel bundle from another working directory (search API and an MCP `initialize`). CI job `docs-targets` (on request: `-f jobs=docs-targets`). A fresh checkout gave 4 148 files (static), 5 550 (Pages, with `_data`), 4 152 (Netlify), 4 150 (Vercel static).
- **Deploys.** `docs-deploy.yml` (`workflow_dispatch` only): inputs targets, base, public URL (required: the prerendered sitemap, robots.txt and llms.txt would name `http://localhost`; `check:targets` checks sitemap entries against it), versions and `deploy`; per target it runs `check:targets <target>` with full history, then `wrangler@4.168.0 pages deploy`, `netlify-cli@27.20.1 deploy --no-build` or `vercel@66.6.0 deploy --prebuilt` through `pnpm dlx` (repo secrets `CLOUDFLARE_API_TOKEN`/`CLOUDFLARE_ACCOUNT_ID`, `NETLIFY_AUTH_TOKEN`/`NETLIFY_SITE_ID`, `VERCEL_TOKEN`/`VERCEL_ORG_ID`/`VERCEL_PROJECT_ID`; vars `DOCS_CF_PAGES_PROJECT`, `DOCS_EDIT_URL`). Wrangler is not a dependency (it downloads workerd); `wrangler pages dev` stays a manual smoke in `apps/docs/README.md`. **[verify]** on a first real deploy: Netlify's function finding `.data`, Vercel's `nodejs24.x` runtime and the `__ket_path` rewrite.

## 13. Next to the dashboard: `bill.toml` and Ket's `/docs` proxy

### 13.1 Decision: Ket proxies `/docs/` to the container

Options were (a) Ket's public listener proxies `/docs/` to the docs container, (b) a separate published port, (c) a separate hostname. **(a)**, because:

- the one-hostname rule (01 §2.3, OD-86) holds: no new port, TLS certificate, reverse-proxy rule or DNS name;
- `/docs` is already Ket's (01 §2.3 lists it; `KET_DOCS_URL` defaults to `<KET_PUBLIC_URL>/docs`), so error `type` links, help links and the raw `.md` URLs of 07 §7 keep their addresses whether or not the container runs;
- the help sheet fetches `.md` same-origin, with no CORS;
- the container stays on the install's Docker network with no published port;
- the cost is small: docs traffic is cached static files streamed through Finch on the `api` role.

`[docs] publish_port` still offers (b) for an admin who wants the site on its own hostname behind their own proxy.

### 13.2 `KetWeb.Docs` (#609)

In `KetWeb.PathDispatch` on the `api` role:

- **`KET_DOCS_UPSTREAM` set:** `GET` and `HEAD` on `/docs` and `/docs/*` and `POST /docs/mcp` are streamed to the upstream (Finch, no buffering). Cookies and `Authorization` are stripped (the site needs neither and must never see a session); `x-forwarded-for`, `-proto`, `-host` added; hop-by-hop headers dropped; request bodies ≤ 1 MB; timeouts 10 s (30 s for `/docs/mcp`). Any other method answers `405`. When the upstream fails or times out, a `.md` path falls back to the bundled file and anything else answers `502` with a link to the `.md` twin.
- **Unset:** the raw markdown routes of 07 §7 (built here, they were never built): `GET /docs/<path>.md` from the active local docs tree (§14.3), `/docs/<path>` → `301` to `.md`, `/llms.txt`, `/llms-full.txt`, with `ETag` and `Cache-Control: public, max-age=300`. Unauthenticated, as 08 §4.5 decided.
- Root `/llms.txt` is always Ket's own (the active local tree's), never proxied.

As built (Milestone H, #609): `KetWeb.Docs` with its own Finch pool (`KetWeb.Docs.Finch`, 32 connections, started on every node). A 5xx status from the upstream counts as a failure (decided before any byte is sent); a failure after the answer started ends the chunked body early (`shortcut:` in the module). The answer's `Set-Cookie` and `x-request-id` are dropped too (Ket's request id stays), and the request carries Ket's `x-request-id`. A fallback answer has `x-ket-docs-fallback: bundled`; `/llms.txt` and `/llms-full.txt` fall back like `.md` paths. Unset mode also answers `/docs/llms.txt`, `/docs/llms-full.txt` and `/docs/<section>/llms-full.txt` (07 §7), sends folders and `/docs` to their `README.md`, and adds `X-Content-Type-Options: nosniff`; `llms-full.txt` is `Ket.Docs.llms_full_txt/1` (a bundled file wins, else the searchable markdown concatenated with `<!-- source: <path> -->` lines, cached per root and section). `KET_DOCS_UPSTREAM` is in `Ket.Config` and `.env.example`, and `ket-setup` treats it as managed (never asked). User docs: `docs/guides/self-hosting/docs.md`.

### 13.3 The hidden `[docs]` table (#610)

```toml
[docs]                                # hidden: ket-setup never asks; add it by hand
enabled = true
image = "ghcr.io/<owner>/ket-docs"    # default: [image] repo + "-docs"
tag = "1.0.0"                         # default: [image] tag (follows upgrades)
container = "ket-docs"                # derived: <name>-docs
publish_port = 0                      # 0 (default): not published; else 127.0.0.1:<port> → 3000
memory = "256m"
features = { feedback = false, open_in = true }   # DOCS_FEATURE_* overrides
public_url = ""                       # DOCS_PUBLIC_URL inside the container (version links)
edit_url = ""                         # DOCS_EDIT_URL
versions_url = ""                     # DOCS_VERSIONS_URL (added, #610 review)
```

- **Hidden** = never prompted, also not in `--expert`: expert mode walks Ket's own env vars (11 §12.3 row 11), and the container adds an image pull to every install that the owner did not ask for. `KET_DOCS_UPSTREAM` is left out of the expert env list because ket-setup derives it from `[docs]`. The table is documented in `docs/reference/bill-toml.md` and the hosting docs.
- **Create:** pulled with Ket's image (same ghcr auth), container `<name>-docs` on the install network with `--restart unless-stopped`, `--read-only`, a tmpfs `/tmp`, the memory limit, the install label and a health check; Ket gets `KET_DOCS_UPSTREAM=http://<name>-docs:3000`. No volume, no secret.
- **Reconcile and upgrade:** compared by the `io.ket.spec` label like every container; `ket-setup upgrade` moves the tag with Ket's unless `tag` is pinned in the bill. `enabled = false` or a removed table stops the container, drops `KET_DOCS_UPSTREAM` from Ket and reports it; it is removed only by `uninstall` (11 §12.5 rule).
- `status` lists it with health; `uninstall` removes it with the rest; `--dry-run` prints its commands; `restore` honours the table.

As built (Milestone H, #610): `Answers.docs` (`packages/setup-cli/src/model.ts`), read by `fromBill` through the `bill-keys.ts` table (new key type `inline table` for `features`, whose names are `DOCS_FEATURES`, kept equal to `apps/docs/app/features.ts` by a test). The tag follows `[image] tag` unless the bill has a `tag` key (`pinned`); `setBillTag` now rewrites only the `tag` inside `[image]`, so a pinned `[docs] tag` survives `upgrade`. A changed docs spec is recreated without a confirmation (no volume). The container uses the image's own `HEALTHCHECK` (no `--health-cmd`) and gets `DOCS_PUBLIC_URL` (default: `[ket] public_url`), `DOCS_EDIT_URL` when set and one `DOCS_FEATURE_<NAME>` per switch; it runs before the Ket container, so `restore` starts it with the databases. `--bill` and `restore --bill` check and pull its image after Ket's. A disabled or removed table stops a running `<name>-docs` (`docker stop -t 10`), reports it instead of the "not in the bill" warning, and `status` shows no drift for it while stopped. `KET_DOCS_UPSTREAM` in `[env]` is a parse error (`[docs]` sets it). Tests: `packages/setup-cli/test/bill.test.ts` (`[docs]` rows), `setup.test.ts` (never asked, `--expert` with every group open), `restore.test.ts`.

## 14. Agent docs tools and docs sources

### 14.1 Three sources

| Source | What | When |
|---|---|---|
| Bundled | `priv/docs` of the image (07 §7) | default; offline |
| Refreshed bundle | a docs bundle of the same release line downloaded into the instance (§14.3) | after a refresh; replaces bundled as the local tree |
| Docs MCP | a remote docs MCP: the instance's docs container (`<KET_DOCS_UPSTREAM>/docs/mcp`), the public site, or any URL (another Ket's `/mcp?profile=docs` works too: same tools) | when `KET_DOCS_MCP` is set |

`Ket.Docs` gets `Ket.Docs.Store` (the active local tree: bundled or an extracted bundle; swapped atomically on every node) and `Ket.Docs.Remote` (a small MCP client: Streamable HTTP POST, `initialize` cached 10 min, `tools/call`; 5 s timeout, 256 KB answer cap, a 60 s circuit breaker after 3 failures). Remote requests go through `Ket.Egress` with the instance's policy (the `instance` target is a private address the admin chose, allowed as in OD-29).

### 14.2 Tools

- The docs Ops `docs.search`, `docs.read`, `docs.script_api` gain `source` (`auto` default, `local`, `remote`) and `version` (remote only); `auto` uses the remote MCP when set and healthy, else the local tree. Every answer carries `source` and `version`.
- **New** `docs.sections` (`mcp:connect`, read): `{path?, source?}` → the nav tree of the active source. Agent tool and MCP tool `docs_sections` (agent core set and the docs profile).
- The agent's docs tools are `docs_search`, `docs_read`, `docs_sections`, `docs_script_api`, in the stable order of 07 §5.5; the ≤ 10k-token tool budget is re-checked.
- Remote answers are wrapped as untrusted content for the model (07 §5.14), since the URL is admin-chosen and may be public.
- Citations: the agent links a docs answer to the site page when the docs site is reachable (`KET_DOCS_UPSTREAM` or `KET_DOCS_PUBLIC_URL`), else to the help sheet.

### 14.3 Docs bundles (download and refresh)

- **Published by the site build** (switch `BUNDLES`): per version `<base>/bundles/index.json` (`[{version, commit, built_at, sha256, bytes, files}]`) and `<base>/bundles/ket-docs-<x.y>.tar.gz`, holding the same tree as `priv/docs` (prose, generated references, the bundle's `llms.txt`) without `plan/` and `spikes/`.
- **Refresh** (`docs.refresh`, Oban job on the `jobs` role): source URL = `KET_DOCS_BUNDLE_URL`, else `<KET_DOCS_UPSTREAM>/docs/bundles`, else `<KET_DOCS_PUBLIC_URL>/bundles`. Takes only the entry for the server's own `x.y` (docs must match the code), skips when the commit is already active (as built: when the entry's sha256 is already active, since a build without git reports commit `unknown`), downloads ≤ 64 MB, checks sha256 and bytes, and checks every tar entry (regular files only, `.md`, `.txt` and `.json`, no absolute paths, no `..`, ≤ 512 KB each as `Ket.Docs` already caps). Stored in `Ket.Storage` at `docs-bundles/<sha256>.tar.gz`; row `docs_bundles`.
- **Activate:** on success the bundle becomes active unless `activate: false`; PubSub `docs:active` makes every node extract it to `<KET_DATA_DIR>/docs/<sha256>/` (verifying sha256 again) and swap `Ket.Docs.Store`; the BM25 index is per root, built on first use as today. A node that cannot extract stays on the bundled tree and reports it in `docs.status`. The last 3 bundles are kept; `docs.activate` with `bundled` goes back to the image's tree.
- **Auto refresh:** `KET_DOCS_AUTO_REFRESH` = `off` (default), `daily` or `weekly`.

### 14.4 Settings (instance settings, live; env var wins, 01 §10.4)

| Var | Default | Meaning |
|---|---|---|
| `KET_DOCS_UPSTREAM` | — | URL of the docs container; set → `/docs/` is proxied (§13.2) |
| `KET_DOCS_PUBLIC_URL` | baked at release build (empty when none) | the public docs site; offered as an agent source, version links, bundle source |
| `KET_DOCS_MCP` | empty (off) | agent docs MCP: `instance`, `public` or an `https://` URL |
| `KET_DOCS_AUTO_REFRESH` | `off` | `off`, `daily`, `weekly` |
| `KET_DOCS_BUNDLE_URL` | derived (§14.3) | where refresh looks for `index.json` |

They are read and written with the existing `instance_settings.get` / `instance_settings.update` Ops (`Ket.Config.Instance`), so the dashboard, the agent and the API share them.

### 14.5 Ops (toolset `docs`; REST, MCP and agent, R-3)

| Op | Permission | Risk | Notes |
|---|---|---|---|
| `docs.search`, `docs.read`, `docs.script_api` | `mcp:connect` | read | existing; gain `source`, `version` |
| `docs.sections` | `mcp:connect` | read | new; agent core and docs profile |
| `docs.status` | `mcp:connect` | read | active local tree (bundled or bundle id, version, commit, files), remote MCP (URL, last check, latency, tools, error), upstream site health, auto refresh (last and next run) |
| `docs.mcp_test` | `instance:admin` | read | `{url}` → `initialize`, `tools/list`, one search: protocol version, tools, latency, error |
| `docs.refresh` | `instance:admin` | write, long-running | `{source_url?, activate?}` → a `dcb_` bundle; audited |
| `docs.bundles_list` | `instance:admin` | read | paged |
| `docs.activate` | `instance:admin` | write, confirm | `{bundle_id}` or `bundled`; the inverse (undo) re-activates the previous tree; audited |
| `docs.bundles_delete` | `instance:admin` | delete | not the active one; audited |

As built (Milestone H, #611): `Ket.Docs.Store` (a GenServer on every node, the active tree in `:persistent_term`; `Ket.Docs.root/0` reads it, so `KetWeb.Docs`, the MCP resources and the Ops all follow a swap), `Ket.Docs.Bundles`, `Ket.Docs.Remote` and `Ket.Docs.Source` (the source rules). Decided here: the remote client speaks 2026-07-28 only (`server/discover` is the handshake cached 10 min; both Ket and the site answer it) and sends no credentials, so another Ket counts only with `KET_MCP_PUBLIC_DOCS`; a remote tool's own error (`isError`, e.g. `not_found`) is an answer, not a failure (no fallback, no breaker count); callers without an actor (public docs) always read the local tree, which also stops two instances pointing at each other from looping; local answers carry `url` (the site page) when `KET_DOCS_UPSTREAM` with `KET_PUBLIC_URL`, or `KET_DOCS_PUBLIC_URL`, is set. The docs profile and the agent list exactly the docs reads (plus `ops_describe` in the profile); the admin Ops are in toolset `docs` but neither public nor offered to the agent up front (`ops_call` reaches them). `docs.refresh` reads the index synchronously (`skipped` when the commit is active), then queues `Ket.Docs.Jobs.Refresh` (queue `default`; the same worker's daily 04:29 UTC cron is the auto refresh, `weekly` = 6.5 days since the last fetch). Bundles also inflate to at most 256 MB and refuse `plan/` and `spikes/` entries; directories are allowed entries. `docs.activate` swaps this node first and changes nothing when it cannot (the row becomes `missing` when the object is gone); its undo is `none`: the generic inverse takes the call's own `bundle_id`, so the answer names `previous` instead. `docs.bundles_delete` is `destructive` (the Op risks have no `delete`). The site build writes `public/bundles/` (`app/content/bundle.ts`: a deterministic ustar + gzip, files over 512 KB left out with a warning; line from `DOCS_BUNDLE_VERSION` or `server/mix.exs`, commit from `DOCS_COMMIT` or git), `check:size` holds it to 64 MB. Not built: baking `KET_DOCS_PUBLIC_URL` into the release (it stays an unset setting until a public site exists, 30 Q1). User docs: `docs/guides/self-hosting/docs.md` (§ The agent's docs).

### 14.6 Dashboard (#612)

Settings → Instance → **Docs** (instance admins): agent docs source as a segmented choice (Bundled · This instance's docs site · Public docs site · Custom URL) with Test (`docs.mcp_test`) and the live status; the bundles table (version, commit, built, size, status) with Refresh now, Activate and Delete; auto refresh; the docs site's upstream health and an Open link. Choices whose target is unset are hidden, not disabled (DESIGN.md: hide what does not apply). The help sheet gains an "Open in docs" icon button when the site is reachable.

As built (Milestone H, #612): the page is `/admin/docs` (Instance → Docs; `components/settings/docs.tsx`). The source choice writes `KET_DOCS_MCP` through `instance_settings.update` (Bundled clears it), is read-only when the env var sets it, and Test calls `docs.mcp_test` with the unsaved choice; the live status is `docs.status` polled every 15 s. The bundles table has the image's own docs as its first row ("Bundled", activated with `bundled`) and polls while a bundle downloads; the `docs_*` settings moved from Instance settings to this page. The dashboard has no help sheet yet (08 §4.5 was not built), so "Open in docs" is the help menu's Documentation item: `GET /api/v1/instance` gained `docs_url` (`Ket.Docs.site_url/1` of the docs root; null when no site is set; configuration only, not probed), and the item falls back to the source repository. Agent citations: a `docs.read` / `docs.search` tool card lists up to 5 cited pages under it, the answer's http(s) `url` or else the raw `/docs/<path>` (untrusted remote URLs of other schemes and paths with `..` are dropped).

## 15. Other features (features default yes)

1. Sitemap (`sitemap.xml`, latest version) and `robots.txt` (`DOCS_PUBLIC=false` → disallow all).
2. A changelog page from `CHANGELOG.md` with an Atom feed.
3. API changelog per version from the `oasdiff` output of 08 §4.3 linked from Op pages ("changed in x.y").
4. Deprecated badges and the replacement Op from OpenAPI `deprecated` and the Op metadata.
5. Keyboard: `⌘K` search, `[` and `]` previous and next page, `t` theme, `c` copy page; a `?` sheet listing them.
6. Heading anchor links with copy-on-click; deep links to a field row of a field table (`#body.flags[].key`).
7. 404 page with search results for the missing path's words and the alias table.
8. Page feedback (off): "Was this helpful?" yes/no plus text, sent with `@ket/js` feedback to a Ket instance named by `DOCS_KET_URL` and a `pk` key; dogfoods Ket.
9. Analytics (off): pageviews and search queries to that same Ket instance with `@ket/js`, cookieless consent mode.
10. Print stylesheet; `prefers-color-scheme` respected on first paint.
11. "Copy as cURL" on every Op example block, not only in the panel.

## 16. CI checks

New job `docs-site` (PRs touching `docs/**`, `apps/docs/**`, `packages/script-types/**`, `packages/setup-cli/src/**`, `server/priv/openapi/**`, `runtime/script-api/**`), next to the existing `docs` job:

| Check | Fails when |
|---|---|
| `typecheck`, `lint`, `test` (Vitest) | as usual |
| `build` (target `docker`, latest version) | the build fails, a prerendered route errors, a markdown link or anchor is broken |
| `check:links` | an internal link or anchor in the built HTML is broken (external links weekly, cached) |
| `check:snippets` | runs the existing `scripts/docs/check-snippets.mjs`; plus every `tryit` fence parses and names an existing Op or hook |
| `check:mock` | an Op's example request fails its validator, or the mock's answer fails the Op's response schema, for any Op of `ket.json` (100 % coverage) |
| `check:coverage` | an Op, MCP tool, field, util, hook, webhook event, env var or bill key lacks a description or an example (a reasoned allowlist file names exceptions) |
| `check:size` | a budget below is exceeded |
| `check:mcp` | MCP conformance with `@modelcontextprotocol/client` 2.4.0 against the built server on port 0 (both protocol eras, all five tools, resources) |
| `check:targets` | the `cloudflare`, `netlify` and `vercel` outputs miss their function, `_routes.json`, headers or Build Output API schema, or exceed the per-target file count (Pages: 20 000 files per deploy **[verify]**); runs only when `apps/docs/adapters/**` or the config changes, or on request (`gh workflow run ci.yml -f jobs=docs-site`) |

Size budgets:

| Item | Budget |
|---|---|
| Initial JS of a prose page | ≤ 90 KB gz |
| The app a page starts on demand (React, React Router, page modules) | ≤ 135 KB gz; at load only on reference pages with the try-it column at 1280 px and wider |
| CSS | ≤ 20 KB gz |
| Try-it core chunk (worker, engine, panels) | ≤ 120 KB gz, plus ≤ 60 KB gz per tag's validators |
| Script runner chunk (Sucrase and the shim) | ≤ 250 KB gz, lazy |
| Search index per version | ≤ 600 KB gz, lazy |
| Prerendered HTML of a reference page | ≤ 150 KB |
| `llms-full.txt` | ≤ 5 MB |
| Docs bundle | ≤ 64 MB |
| `ket-docs` image | ≤ 150 MB compressed (checked by the manual workflow) |

As built (Milestone H), what keeps the budgets of the initial JS and of a reference page's HTML, unchanged since #600:

- **The app starts on demand.** React and React Router alone are over 90 KB gz, so a page ships them inert: `root.tsx` turns React Router's module script and preloads into a `text/plain` script (`#app-entry`), and `app/boot.js` (deferred, under 4 KB gz, plain JavaScript served as a file) runs it on the first hover, focus, press or shortcut that reaches a link or a button. A click or shortcut that comes earlier is held and replayed once the app is live (`ket:live`); a held link opens as a normal page after 1 s, so a slow load blocks nothing. When the app's files do not load, links open as normal pages at once and any other control shows a message with a Reload button. Code blocks are copied by `boot.js` itself, and an early "Copy page" starts its clipboard write there, because Safari refuses the clipboard outside the reader's gesture; a refused copy leaves the code selected and says so. When `boot.js` itself does not load, `_config.js` drops the `js` class and the page looks as it does without JavaScript. A reference page with the try-it column starts the app at once at 1280 px and wider, since its panel starts open. `boot.js` also owns the "On this page" highlight. `check:size` counts what a page loads by itself (script tags, preloads, imports of inline module scripts) and holds the app to its own budget, since the reference pages with the try-it column are the exception that loads it without a click.
- **One copy of everything.** The sidebar tree is in the document once; the phone sheet renders its links when it first opens. The article is in the document's body only: the loader's `html` is not enumerable for a document, so the hydration data leaves it out and `Article` reads it back from the DOM; client navigations (`.data`) carry it. Rows of the tree and of "On this page" are styled by element (`.nav`, `.toc`), and Shiki tokens carry a class per color (`c-k`, `c-s`, …) instead of a style, none for the plain color.
- **Large reference pages load in two steps.** Toolsets, hooks, webhook events, the script globals (up to 860 KB of HTML) and Op pages mark each section's body in `content/reference.ts`; past 80 KB of article, `content/sections.ts` leaves the remaining bodies out of the document (headings and leads stay) and writes them to `<version base>/_sections/<path>.<hash>.json`. `boot.js` puts them in right after load, keeps the linked or topmost heading where it is, and shows nothing below the first gap before that (10 s at most), so nothing in view moves. The static hosts cache `_sections/*` for a year like `assets/*`, since the names carry the content's hash. Without JavaScript, or without the file, the headings stay with a link to the markdown twin. Twins, search, the MCP and client navigations use the whole page.

The `docs` job's drift check covers the new generated files of §5.2. `plan-registry` covers the new prefix and env vars.

## 17. Test plan (mocks and fakes only)

- **Content (Vitest):** nav from README lists, aliases and redirects, `<!-- ket: … -->` metadata, GitHub alerts, tab groups, `tryit` fences, link rewriting, slugs equal to `Ket.Docs` section anchors (shared fixture), versions manifest on a fixture git repo with tags and `release/*` branches, shallow-clone fallback.
- **Mock (Vitest):** routing over the full `ket.json`; validation errors in Ket's problem shape; store create/list/get/update/delete and pagination; idempotency replay and mismatch; confirm, dry-run and long-running Ops; every error of an Op's `x-ket-errors`; determinism of samples.
- **Panels:** MCP shim against the golden MCP responses; the script runner runs the four owner examples and every recipe against fixture ctxs with the expected effects; webhook sign and verify against the vectors shared with `Ket.Webhooks.Verify`; the bill panel against `packages/setup-cli` fixtures (valid bills, every error message, `planInstall` output equal to the CLI's dry-run test fixtures).
- **E2E (Playwright, built `docker` target served by `react-router-serve`):** search by keyboard, every panel kind, copy page, version switch, theme, the sidebar sheet at 390 px, pages without JavaScript, `_config.js` switches hide their controls and disable their routes.
- **MCP:** `check:mcp` above; `Ket.Docs.Remote` tested against both the built site server and Ket's own `/mcp?profile=docs`.
- **Server (ExUnit):** `KetWeb.Docs` against a local fake upstream (Bandit on port 0): streaming, header stripping, methods, body limit, timeouts and the `.md` fallback, the unset mode's raw routes and ETags; `Ket.Docs.Remote` against a fake MCP Plug (errors, timeouts, oversize, breaker); bundles against a fake bundle server (good, wrong sha256, oversize, `..` paths, symlinks, other release line) and activation on two nodes with the cluster test helper, rollback to bundled; Op permissions; settings parsing; the `docs_bundles` table on Postgres and SQLite; backup class test.
- **ket-setup:** the fake-docker tests for `[docs]`: create, reconcile, pinned and following tags, `enabled = false`, uninstall, dry-run, restore, parse errors, `KET_DOCS_UPSTREAM` absent from the expert list.
- **Agent:** recorded-response evals (OD-72, $0) for "how do I" questions answered with `docs_sections` and `docs_read`, local and remote sources.
- **Not in tests:** no deploy to Cloudflare, Vercel or Netlify, no GitHub API, no Docker image build (manual workflow, R-25), no benchmarks. `wrangler pages dev` is a manual local smoke documented in `apps/docs/README.md`.

## 18. Data model, IDs, configuration

- New prefix `dcb` (docs bundle), registered in 01 §4.2.
- New app-DB table `docs_bundles` (adapter-neutral, 01 §5.3): `id` (`dcb_`), `version` (`x.y`), `commit`, `built_at`, `sha256`, `bytes`, `file_count`, `source_url`, `status` (`downloading`, `ready`, `active`, `failed`, `missing`), `error`, `fetched_at`, `activated_at`, `activated_by`. **Backup class** `{:excluded, "a download cache of docs bundles; refresh fetches it again"}`: the docs settings themselves live in `instance_settings` (class `:instance`), so a restored instance re-downloads with the same settings. Storage objects under `docs-bundles/`.
- New env vars (01 §10.4): `KET_DOCS_UPSTREAM`, `KET_DOCS_PUBLIC_URL`, `KET_DOCS_MCP`, `KET_DOCS_AUTO_REFRESH`, `KET_DOCS_BUNDLE_URL`. The docs image's own variables use the `DOCS_` prefix (they configure a separate service, not Ket).
- No new permission resource (`instance:admin`, `mcp:connect` exist), no new key kind, no hook, no webhook event.

## 19. Roadmap fit

- #121 (built) stays the generator base; #601 extends it with the data files.
- #122 (recipes) is folded into #613, which writes the recipes with the rest of the content; the owner-examples job (#127) still tests them.
- #123 (llms.txt and docs MCP) is split: the instance's raw markdown and `llms.txt` routes into #609, the site's `llms.txt` and MCP into #605, the agent sources into #611.
- #128 (v1 release) depends on #600–#614.

## 20. Risks

- **React Router 8 still moves** (a minor about monthly). Pin exact, bump deliberately; the framework surface used is small (route modules, prerender, `buildEnd`, one handler per platform).
- **Host adapters lag v8** (Vercel today, Netlify unverified). Own Build Output writer, an equivalent fallback for Netlify, `check:targets` on every adapter change.
- **Static host file limits** with many versions × 1 185 Op pages. Per-target version caps, the file-count check, and Op pages rendering field tables from one per-tag data file rather than per-page data.
- **Mock drift** from the server. The mock is generated from the version's `ket.json`; `check:mock` exercises every Op; MCP goldens come from Ket's tests.
- **Readers mistake the mock for a real call.** Every panel says Mock; code samples carry placeholders only.
- **Prompt injection through remote docs.** Remote answers are untrusted content for the agent (07 §5.14); the URL is admin-only (`instance:admin`).
- **Proxy load on the `api` role.** Static, cacheable files streamed without buffering; the Helm Ingress bypasses Ket.
- **Content volume.** "Extensive" content is the largest part of the work; #613 is split by tab when built, and the coverage check keeps generated pages honest.
- **GitHub and site rendering diverge.** Only GitHub-compatible syntax is allowed (§5.3); the site renders GitHub alerts, tabs and `tryit` fences as enhancements of plain markdown.

## 21. Open questions with proposed defaults

| # | Question | Proposed default |
|---|---|---|
| Q1 | Public docs domain | None chosen (OD-75 still holds for Ket itself). The deploy workflow takes the URL; `KET_DOCS_PUBLIC_URL` is baked from a release workflow input, empty until the owner picks one; the "Public docs site" choice stays hidden while empty. |
| Q2 | Base path | `/` on a public domain, `/docs` in Docker and behind Ket. |
| Q3 | Versions kept on the public site | Every minor of the current major plus the last minor of each earlier major; `next` off. The Docker image holds its own line only. |
| Q4 | Docs fixes after a release | `release/x.y` branches, docs-only cherry-picks; tags only until the first branch exists. |
| Q5 | Open-in-AI targets | ChatGPT and Claude, plus "Copy prompt"; others by `DOCS_OPEN_IN`. |
| Q6 | Does `--expert` show `[docs]`? | No (§13.3). |
| Q7 | Site feedback and analytics through a Ket instance | Built, off by default. |
| Q8 | Edit link target | From the deploy and release workflow input; no edit links while unset. |
| Q9 | Auth on the site's MCP | None (public docs); host rate limits; 10 req/s per IP in Docker. |
| Q10 | Move today's pages into tab folders | Yes, once in #613, old paths kept as aliases (§6.2). |
| Q11 | Netlify adapter with React Router 8 | Use `@netlify/vite-plugin-react-router` 4.0.0 if #607 verifies it; else an own writer like Vercel's. |
| Q12 | Auto refresh of docs bundles | Off; admins refresh by hand or pick daily or weekly. |
