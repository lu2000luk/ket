# 08 — Dashboard, public API surface, docs, operations

Status: draft v2 · 2026-11-20 (owner answers of `10-decisions.md` Part 2 applied) · owner of this file: principal engineer (UI/docs/ops)
Scope: the dashboard SPA (`apps/web`), the public API surface (REST/OpenAPI, versioning, outbound webhooks), the markdown docs in the repo (`docs/`), and everything operational (self-hosting with Docker, upgrades, backups, observability of Ket itself, instance admin, SSO/SAML/SCIM, testing strategy, releases, licensing).
Out of scope (designed elsewhere, consumed here through the interfaces in §11): query language, ingest/wire, flags evaluation, AI proxy, scripting runtime, agent/MCP internals, crash grouping, messaging, compliance internals.

Binding foundation: `01-architecture.md` (conventions §15, glossary §16, perf table §11) and the owner rulings R-1..R-6 / answers OD-01..OD-88 in `10-decisions.md` Part 2, which override this file. Deployment model (R-1): self-hosted only, one owner per install, every dashboard member and script author is a trusted admin; end users of the customer's app (public keys, share links) stay untrusted. Tiers (R-2): **v1** or **later**, nothing else. Markers: **[added]** = not in the owner's spec; **[verify]** = fact to re-check at kickoff; **[spike S-xx]** = time-boxed experiment with fallback; **[est.]** = number re-based to the 4 vCPU / 8 GB / NVMe reference (OD-39), to be confirmed by benchmark. New IDs, error codes, permissions and tables this file needs are listed in §11.2 and MUST be added to `01-architecture.md` first.

---

## 0. Decisions at a glance

| # | Decision | Choice | Why (short) |
|---|---|---|---|
| U1 | Dashboard delivery | TanStack Start, `spa: { enabled: true }`, shell `/_shell.html`, served by Phoenix. No server functions. | Owner: server fully Elixir. SPA mode prerenders only the root shell; server functions would need a JS server ([TanStack SPA mode](https://tanstack.com/start/latest/docs/framework/react/guide/spa-mode)). |
| U2 | Data loading | Browser calls `/api/v1` directly through `@ket/api` (generated from OpenAPI) + TanStack Query v5. Route loaders call `queryClient.ensureQueryData`. | One API for UI, SDKs, MCP, agent; parity by construction (01 D13). |
| U3 | Realtime | One Phoenix Socket (`/socket`, npm `phoenix`), channels for invalidation, live tails, agent runs, deploys, jobs. | Already in the stack; multiplexed; presence for free. |
| U4 | UI kit | coss ui via shadcn CLI (`pnpm dlx shadcn@latest init @coss/style`), Base UI, Tailwind v4 ([get started](https://coss.com/ui/docs/get-started)). | Owner choice. |
| U5 | Charts | **uPlot** for all time-series (line/area/bar/stacked); hand-written SVG for funnels, retention, sparklines; **ECharts (modular, lazy)** only for sankey/paths, geo map, treemap. Server-side downsampling; client never receives 1M points. | uPlot is the fastest canvas time-series lib and ~22 kB gz; ECharts covers exotic charts but is ~157–177 kB gz ([TanStack Charts comparison](https://tanstack.com/charts/latest/docs/comparison)). Confirmed by **[spike S-UI1]**. |
| U6 | Tables | TanStack Table v8 + TanStack Virtual v3, rendering coss `Table` markup. Server-side sort/filter/keyset pagination for anything > 5k rows. | Headless, tiny, already in the TanStack family. |
| U7 | Code editor | Monaco (`monaco-editor` ESM, self-hosted, no CDN) via `@monaco-editor/react` with `loader.config({ monaco })`; Ket `.d.ts` injected with `addExtraLib`. Lazy chunk, only on script/SQL routes. | Only editor with full TS language service in a worker; matches what script authors expect. |
| U8 | i18n | Paraglide JS 2 (compiled, tree-shakable messages); English only in v1, all strings externalized from day one. | Compiled messages cost ~0 runtime; lists TanStack Start support ([paraglide-js](https://github.com/opral/paraglide-js)). |
| U9 | Viewport | **Desktop only** (OD-16): designed for ≥ 1280 × 720, no responsive layouts or mobile views; narrower windows scroll horizontally. | Removes breakpoint and touch work on ~120 screens. |
| A1 | Public API | REST + OpenAPI 3 generated from the Ops registry with `open_api_spex` (3.22.x, MPL-2.0 [verify latest]). **Every Op is on `/api/v1`** (R-3): nothing is dashboard-only or script-only. **No GraphQL.** | §3.1. |
| A2 | API versioning | URL major (`/api/v1`), additive-only within a major (`oasdiff` gate), `Deprecation` + `Sunset` headers, ≥ 12 months overlap of majors. | Boring, cache-friendly, matches SDK major pinning. |
| A3 | Outbound webhooks | Per environment and per org (OD-84). Standard Webhooks signing (`webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<b64>`) ([spec](https://raw.githubusercontent.com/standard-webhooks/standard-webhooks/main/spec/standard-webhooks.md)); delivery implemented by `Ket.Pipelines`. | Receivers can use off-the-shelf verifier libraries. |
| D1 | Docs | **Markdown in the repo** (`docs/`, R-4) is the source; **R-50** adds the docs site `apps/docs` (React Router 8 framework mode, plan 30) that renders it, deployable to Cloudflare Pages, Vercel, Netlify or as the `ket-docs` container behind Ket's `/docs/`. No Fumadocs/Starlight/Mintlify product: an own minimal app on DESIGN.md tokens. References (REST from OpenAPI, script API from `.d.ts`, MCP, registries) are generated to committed markdown plus data files. `llms.txt` + the docs MCP (OD-71) serve the files. Versions per release line on the site (R-50 supersedes OD-78 there). | GitHub and agents still read markdown directly; the site adds search, try-it against a mock, versions and its own MCP without a second copy of any text. |
| D2 | Docs-as-code | Every TS snippet type-checked; every recipe is a real script with a test run in the scripts runtime; every curl example run against compose in CI; generated references fail CI if stale. | Owner's examples become tested recipes. |
| O1 | Self-host | **Docker only** (OD-85): docker-compose single node and Helm chart, both v1. Same image `ghcr.io/<org>/ket` (OD-83). | 01 §10. |
| O2 | Metrics | `telemetry_metrics` definitions + **Peep** reporter (Prometheus exposition on admin port) ([peep](https://github.com/rkallos/peep)); Grafana dashboards + Prometheus alert rules shipped in `deploy/`. PromEx not used. | Peep uses histograms (no sampling), low overhead, current releases (4.x in 2026). PromEx latest dated release I found is 1.11.0 (2024) ([hex](https://www.hex.pm/packages/prom_ex)). |
| O3 | Traces | OpenTelemetry Erlang SDK + OTLP exporter, opt-in (`KET_TELEMETRY_OTLP_ENDPOINT`), `traceparent` propagated into workerd invocations and outbound calls. | Standard; vendor-neutral. |
| O4 | Backups | App DB: provider-native (AlloyDB/PG PITR), Litestream 0.5.x or `VACUUM INTO` for SQLite file; ClickHouse: native `BACKUP … TO Disk` (local disk default) or `TO S3` (documented) (OD-79), full + incremental, orchestrated by an Oban job; restore drill in CI weekly. | §7. |
| O6 | SSO | OIDC via `oidcc` (v1); SAML via `ex_saml` **[verify maintenance]** or IdP broker fallback (later); SCIM 2.0 in-house (later). | No maintained Elixir SCIM library found; SCIM subset is small. |
| O7 | Load testing | k6 only (no Tsung). | Binary bodies, thresholds in code, JS shared with SDK fixtures; one tool. |
| O8 | Releases | SemVer server image + Helm chart; SDKs versioned independently with Changesets; cosign-signed multi-arch images with SBOM. One v1 release, no date (OD-88); no formal support window (OD-80). | §9.7. |
| O9 | License | **AGPL-3.0** (R-6, OD-01). | §9.8. |

---

## 1. Feature table (this file's scope)

Owner-listed items unmarked; everything else **[added]**. Tier: v1 / later (R-2).

| Area | Feature | Tier |
|---|---|---|
| Dashboard | Full dashboard for every subsystem (page map §2.5) | v1 (v1 rows of 01 §1) |
| | AI agent panel in the dashboard: chat, streamed steps, tool-call diffs, confirmations, audit links; read-only agent for viewers (OD-73) | v1 |
| | Command palette (Cmd/Ctrl-K): navigate, search entities, run Ops ("toggle flag X in staging") **[added]** | v1 |
| | Org / project / environment switcher, env-colored chrome (production = red accent) **[added]** | v1 |
| | Live event tail with server-side filters **[added]** | v1 |
| | Script editor: Monaco + Ket types, test runner, diff between versions, deploy/rollback, invocation logs | v1 |
| | Light / dark / system theme | v1 |
| | Keyboard shortcuts + shortcut sheet **[added]** | v1 |
| | Onboarding checklist + SDK snippet generator per client/platform **[added]** | v1 |
| | Sudo mode (re-auth before sensitive actions) **[added]** | v1 |
| | Presence ("Ana is editing this flag") and edit-conflict warnings **[added]** | v1 |
| | Public read-only links and embeds for dashboards/insights (signed, expiring, revocable; §2.14) (OD-15) **[added]** | v1 |
| | Notifications center (alerts, deploy results, agent completions) **[added]** | v1 |
| | Export any table/chart (CSV/PNG) **[added]** | v1 |
| | i18n: additional locales (de, fr, es, ja, pt-BR) **[added]** | later |
| | Responsive / mobile layouts | not planned (desktop only, OD-16) |
| Public API | REST API + OpenAPI document; every Op callable with API credentials, app API parity with dashboard and scripts (R-3) | v1 |
| | Generated TS client `@ket/api` | v1 |
| | Outbound webhooks per environment and per org (resource changes, alerts, issues, members) (OD-84) **[added]** | v1 |
| | API changelog generated from OpenAPI diffs **[added]** | v1 |
| | Deprecation / Sunset headers, version policy **[added]** | v1 |
| | Generated clients for Python/Go **[added]** | v1 |
| | GraphQL | not planned (§3.1) |
| Docs | Markdown docs in the repo (`docs/`, R-4), rendered by the docs site (R-50, 30) | v1 |
| | Quickstarts per SDK, concepts, guides, recipes (owner's 4 examples as tested recipes) | v1 |
| | Generated markdown references: REST (OpenAPI), script API (`.d.ts`), MCP tools, hooks, errors, permissions, env vars, metrics, webhook events | v1 |
| | Self-hosting guide (compose, Helm, upgrades, backups, sizing, reverse proxy) | v1 |
| | `llms.txt` / `llms-full.txt` and the docs MCP serving the markdown (OD-71) **[added]** | v1 |
| | Migration guides from PostHog / Mixpanel / Sentry / LaunchDarkly **[added]** | v1 |
| | Docs site: tabs, search, try-it panels against an in-browser mock, docs MCP, markdown twins, copy and open in AI, edit links; Pages, Vercel, Netlify, Docker (R-50, 30) | v1 |
| | Versioned docs: one version per release line on the site; instances bundle their own (R-50 supersedes OD-78 for the site, 30 §11) | v1 |
| Ops | docker-compose single node | v1 |
| | Helm chart | v1 |
| | Setup wizard with one-time setup token **[added]** | v1 |
| | Upgrades: release-command migrations, rolling upgrades, N/N-1 skew | v1 |
| | Backups + restore tooling + weekly CI restore drill | v1 |
| | Prometheus metrics, Grafana dashboards, alert rules, OTel traces | v1 |
| | Instance admin console (nodes, queues, runtime, CH health, settings, actions) **[added]** | v1 |
| | OIDC SSO, enforced SSO, verified domains, JIT provisioning **[added]** | v1 |
| | SAML SSO **[added]** | later |
| | SCIM 2.0 provisioning, teams **[added]** | later |
| | IP allowlist for dashboard/API per org **[added]** | v1 |
| | Remote edge in another region (§9.1) **[added]** | later |

Risks
- The page map (§2.5) is ~120 screens, all v1 except rows marked later. Mitigation: no routes are created for `later` rows; v1 screens land behind dashboard feature flags while in progress so navigation stays stable. Desktop-only (OD-16) removes all breakpoint work.

---

## 2. Dashboard (`apps/web`)

### 2.1 Stack and dependencies

| Concern | Package | Version policy | Notes |
|---|---|---|---|
| Framework | `@tanstack/react-start`, `@tanstack/react-router` | 1.x, pinned exact | SPA mode, file-based routes in `apps/web/src/routes` |
| React | `react`, `react-dom` | 19.x | |
| Server state | `@tanstack/react-query` | 5.x | + `@tanstack/react-query-devtools` dev only |
| API client | `@ket/api` = `openapi-typescript` (types) + `openapi-fetch` (runtime, few kB) | pinned | generated in `packages/api-client` from `/api/v1/openapi.json` |
| UI | coss ui (`@coss/*` shadcn registry), Base UI, Tailwind v4 | copied into `packages/ui` | components are source-owned (shadcn model) |
| Charts | `uplot` 1.6.x; `echarts` (modular imports, lazy) | pinned | §2.2 |
| Tables | `@tanstack/react-table` 8.x, `@tanstack/react-virtual` 3.x | pinned | §2.3 |
| Editor | `monaco-editor`, `@monaco-editor/react` | pinned | §2.4 |
| Realtime | `phoenix` (npm, matches server Phoenix 1.8.x) | pinned to server | §2.7 |
| Panels | `react-resizable-panels` | pinned | editor/test/log split views |
| Dashboard grid | `react-grid-layout` **[verify React 19 support; fallback `@dnd-kit/core` + CSS grid]** | pinned | dashboards tile layout |
| Journey canvas (v1) | `@xyflow/react` 12.x + `@dagrejs/dagre` (on-demand "tidy up" only) | pinned | messaging journeys builder: free canvas, manual wiring (05 §11.9, R-28) |
| Tile drag and drop (R-33) | `@dnd-kit/core` 6.3.1, `@dnd-kit/sortable` 10.0.0, `@dnd-kit/utilities` 3.2.2 | pinned | view and dashboard edit mode (15 §5.4); the grid stays CSS grid |
| Chart capture (R-33) | `modern-screenshot` 4.7.0 | pinned | client "as shown" PNG and Copy image (15 §6.2) |
| Markdown | `react-markdown` + `rehype-sanitize` (lazy) | pinned | agent messages, feedback, release notes, help sheet rendering the bundled docs (§4.5) |
| i18n | `@inlang/paraglide-js` 2.x | pinned | §2.11 |
| Testing | Vitest, Testing Library, MSW, Playwright, `@axe-core/playwright` | pinned | §9.6 |

coss ui coverage (56 components on [coss.com/ui](https://coss.com/ui/docs)): Accordion, Alert, Alert Dialog, Autocomplete, Avatar, Badge, Breadcrumb, Button, Calendar, Card, Checkbox, Checkbox Group, Collapsible, Combobox, Composer, Command, Context Menu, Date Picker, Dialog, Drawer, Empty, Field, Fieldset, Form, Frame, Group, Input, Input Group, Kbd, Label, Menu, Meter, Number Field, OTP Field, Pagination, Popover, Preview Card, Progress, Radio Group, Scroll Area, Select, Segmented Control, Separator, Sheet, Skeleton, Slider, Spinner, Switch, Table, Tabs, Textarea, Toast, Toggle, Toggle Group, Toolbar, Tooltip.

Gaps and what fills them (all built in `packages/ui/ket/*` on coss tokens):

| Missing | Fill | Tier |
|---|---|---|
| Charts | uPlot wrapper `<TimeSeries>`, SVG `<Funnel>`, `<RetentionGrid>`, `<Sparkline>`, lazy `<Sankey>`/`<GeoMap>` (ECharts) | v1 |
| Data grid | `<DataGrid>` = TanStack Table + Virtual on coss `Table` | v1 |
| App sidebar | `<AppSidebar>` from Collapsible + Scroll Area (desktop only, collapsible to icons); coss style ships sidebar CSS variables only | v1 |
| Code editor / diff | `<CodeEditor>`, `<CodeDiff>` (Monaco, lazy) | v1 |
| JSON viewer | `<JsonTree>` (virtualized, collapsible; ≤ 2 kB own code) | v1 |
| Stack trace viewer | `<StackTrace>` (frames, in-app toggle, source context) | v1 |
| Log viewer | `<LogStream>` (virtualized, ANSI-free, level colors) | v1 |
| Filter builder | `<PropertyFilter>` (Combobox + Popover; property/operator/value) | v1 |
| Date range | coss Date Picker + presets (`Last 24h`, `7d`, `30d`, custom) | v1 |
| Rule builder (flags) | `<RuleEditor>` (conditions, rollout slider, variant weights) | v1 |
| Agent chat | `<AgentPanel>` on coss Composer + Sheet | v1 |
| Resizable split | `react-resizable-panels` | v1 |

**Installation**: `pnpm dlx shadcn@latest init @coss/style` in `packages/ui`, then `shadcn add @coss/<component>` per component; `apps/web` imports from `@ket/ui`. coss docs examples assume Next.js; nothing is Next-specific beyond font loading, which we replace with self-hosted fonts via `@fontsource-variable/*` (no Google Fonts, CSP-clean).

### 2.2 Charts: choice, data contract, downsampling

**Pick: uPlot for time series.** Rationale: canvas, columnar input (`[xs, ys1, ys2…]` maps 1:1 to the query response), ~22 kB gz, the fastest line/area renderer in public benchmarks (its own claim: 166,650 points interactive in 25 ms ([uPlot](https://leeoniya.github.io/uPlot))); weak on scatter (a 2026 benchmark by a competitor measured uPlot slow at 50k scatter points ([ApexCharts benchmark](https://apexcharts.com/blog/javascript-chart-library-benchmark/))), so scatter is capped and sampled server-side (≤ 20k points) and drawn with uPlot `points` mode or ECharts if the spike says so. Tooltips/legends are our own React overlay (uPlot leaves these to the host).

**Spike S-UI1 (week 2)**, harness `apps/web/bench/charts.spec.ts` (Playwright, Chrome stable, dedicated runner, 4× CPU throttle profile "mid-tier"):

| Scenario | uPlot | ECharts 5/6 (canvas, `large: true`) | TanStack Charts canvas | Pass bar |
|---|---|---|---|---|
| 10 series × 2k points, first render | measure | measure | measure | ≤ 16 ms (unthrottled) |
| 1 series × 100k points, first render | measure | measure | measure | ≤ 50 ms |
| 100k points, drag-zoom frame time p95 | measure | measure | measure | ≤ 16.7 ms |
| 20k scatter | measure | measure | measure | ≤ 100 ms |
| 24 small multiples × 500 points | measure | measure | measure | ≤ 60 ms total |
| JS gz added to route | measure | measure | measure | ≤ 60 kB |

Decision rule: the lib that passes the most rows wins each chart class; ties go to the smaller bundle. Expected result: uPlot for time series, ECharts only for sankey/geo/treemap. Fallback if uPlot fails a bar: ECharts for everything (accept +150 kB lazy chunk on insight routes).

**Data contract** (owned by the query plan; required shape in §11): `POST /api/v1/environments/:env_id/query` takes `resolution: {width_px, max_points}`; the client sends `width_px = container width × devicePixelRatio`. Server rules:
1. Aggregated trends: pick the time bucket so `buckets ≤ width_px` (round up to a human interval: 1m, 5m, 15m, 1h, 1d, 1w); the query is a `GROUP BY toStartOfInterval(ts, …)`, never raw rows.
2. Raw series (e.g., AI latency per request, script CPU per invocation): `largestTriangleThreeBuckets(n)(x, y)` (alias `lttb`, CH ≥ 23.10 ([docs](https://clickhouse.com/docs/sql-reference/aggregate-functions/reference/largestTriangleThreeBuckets))) with `n = min(max_points, 2 × width_px)`, plus a parallel `min/max` per bucket band for spike preservation.
3. Response is columnar JSON: `{"columns":[{"name":"ts","type":"DateTime64"},{"name":"$pageview","type":"UInt64"}],"data":[[1763596800000,…],[12,…]],"meta":{"bucket":"1h","sampled":false,"rows_read":1.2e8,"query_ms":180}}`. Timestamps epoch-ms (UI only; REST elsewhere uses RFC 3339 — this endpoint documents the exception because it is a chart payload).
4. Hard cap 50k points per series per response; above that the server returns `sampled: true`.

Thus "1M points" never reaches the browser; the client budget is "2 × width points per series" and the server budget is the query plan's P15 + ≤ 150 ms for `lttb`.

Chart theming: colors come from CSS variables (`--chart-1…--chart-10`, CVD-safe palette, light/dark variants), read once per theme change with `getComputedStyle` and passed to uPlot/ECharts (canvas cannot read CSS vars itself).

As built (Milestone B, #99): `insights.query` has no `resolution` input, so the contract is kept in the client (`apps/web/src/components/charts/data.ts`): results are turned into columns `[xs, ys…]` with x in **epoch seconds** (what the shapers return and uPlot's native unit, not ms); the "auto" interval picks the smallest interval whose bucket count fits the chart width (rule 1, `autoInterval`, minute only up to 24 h); any series longer than `2 × width × devicePixelRatio` (cap 50k) is downsampled by LTTB plus each bucket's min and max and the edges of null gaps (rule 2/4), and the chart says so to screen readers. Components (`apps/web/src/components/charts`, not `packages/ui` yet): `<TimeSeries>` (uPlot line/area/bar/stacked, React legend and tooltip, drag zoom, compare overlay dashed by bucket index, project timezone via `uPlot.tzDate`), SVG `<Bars>` (grouped/stacked, negatives below the axis: stickiness, lifecycle, time to convert, MRR movements), `<Funnel>`, `<RetentionGrid>` (a real table with shaded cells), `<Sparkline>`, and `<Sankey>` (ECharts sankey, a lazy chunk loaded on the first paths result). Every chart sits in `<ChartFrame>`: "View as table", a text summary on `aria-describedby`, a keyboard crosshair (arrow keys, Home/End, Enter selects a bucket); without a 2D canvas the canvas charts render their table. `--chart-6…10` were added. The UP9 harness gained `points1m` (1M source points through `downsample` then uPlot, bar 50 ms): `pnpm --filter web bench:charts` (never run by agents). `<GeoMap>` is not built: no pinned package ships world geometry, so countries are a table.

Added (R-33, 15 §3.9, §4, §6.3): SVG `<TimeHeatmap>` (punch card, calendar and date × hour grids with marginals, segments and the summary line, a keyboard grid, transposed below 480 px), the ECharts vizzes `pie donut treemap gauge` and `bar_list` as an insight viz; the shaping of "View as table" and the theme derivation move to `packages/chart-render`, which the server render worker (ECharts SSR → SVG → resvg PNG, pdf-lib PDF) shares.

### 2.3 Tables

- `<DataGrid>`: TanStack Table (column defs typed from `@ket/api` schemas), TanStack Virtual row virtualizer (`estimateSize` fixed 36 px, `overscan: 10`), sticky header, column pinning/resizing/reordering, persisted per user in `localStorage` key `ket:grid:<route>:<grid>`.
- Modes: **client** (≤ 5k rows fully loaded: sort/filter in memory) and **server** (keyset cursor from the API; `useInfiniteQuery`; sort/filter become API params). Events explorer, AI requests, invocations, crash occurrences, users are always server mode.
- Markup: real `<table>` with top/bottom spacer rows for virtualization (keeps native table semantics for screen readers; `aria-rowcount`/`aria-rowindex` set to the full count).
- Row detail: side `Sheet` with `<JsonTree>`; deep link via search param `?row=<id>`.
- As built (Milestone F, owner item 3f): `DataGrid paging={query}` takes a list Op's infinite query (`useOpPages` over `limit`/`after`, `useOffsetPages` over `offset`). Search and filters go to the Op (`q` and filter params), never over the loaded rows. Rows load as the end nears the viewport (an IntersectionObserver sentinel, plus a "Load more" button for the keyboard); lists over 150 rows render only the rows in view (fixed row height, spacer rows, `aria-rowcount`/`aria-rowindex` of the full count); three loading rows sit at the end while a page loads; a status line says "Showing N of M" (the Op's `total`), "N loaded, more available" or "End of list, N rows" after several pages. Classic pagination (Previous / Next over 50 rows, "1–50 of M") is a per-grid choice saved in `ket:grid:<id>` beside density and columns. Summary counts (experiment and policy status cards, member and revoked-key counts) read `total` with `limit: 1` instead of counting a loaded page.

### 2.4 Code editor (scripts, SQL, JSON)

- Loading: `monaco-editor` imported as ESM from our own bundle (`loader.config({ monaco })`), workers via Vite `?worker` imports (`editor.worker`, `ts.worker`, `json.worker`); no CDN (CSP `script-src 'self'`). Monaco and its workers load **only on the editor routes** (`/…/scripts/$scriptId/*`; the SQL and JSON payload editors reuse the same lazy chunk on first mount): a lazy chunk, with the workers fetched on first editor mount (`ts.worker` only for the script editor), never in the shell or any other route (owner, 2026-11-21: "only load the editor when needed"). Prefetch: at most on hover of the Scripts nav link; no other prefetch.
- Types: on editor mount fetch `GET /api/v1/projects/:project_id/script-types?version=<compat_date>` → `{files: [{path: "file:///node_modules/@ket/script-types/index.d.ts", content}], hooks: [...]}` and call `monaco.languages.typescript.typescriptDefaults.addExtraLib(content, path)`. The payload is the published `@ket/script-types` bundle plus a **project-specific generated overlay** (`ket-project.d.ts`): literal unions for `ctx.models("<alias>")`, `ctx.clients("<slug>")`, `ctx.config.<key>`, `events.event("<name>")`, `utils.app.db("<connector>")`, so typos in aliases are compile errors. Overlay is cached by `config_version`. npm imports (any package via esm.sh, pinned at deploy, OD-76): the same endpoint returns the `.d.ts` files of the script's pinned imports (the server fetches them from esm.sh's `X-TypeScript-Types` URL and caches by pin), so the browser never calls esm.sh and CSP stays `connect-src 'self'`.
- Compiler options mirror the server build (esbuild target, `lib: ["es2023"]`, no DOM, `strict: true`).
- Features: multi-file scripts (tabs), diff editor between any two `scv_` versions, inline diagnostics from the TS worker, server diagnostics from `scripts.validate` (bundle errors, forbidden imports) as markers, test runner panel (fixtures → `scripts.test` Op in the scripts runtime; streamed logs on channel `job:<id>`), deploy dialog (env, rollout %, confirm in production).
- SQL editor (v1): Monaco SQL mode + schema completion from `GET /api/v1/environments/:env_id/schema`.
- **One editor stack: Monaco.** CodeMirror is not used anywhere (05 aligned). The expanded KEX expression editor reuses the Monaco chunk with a small Monarch grammar and completions from the schema endpoint.
- Small inputs (flag rule expressions, filters): plain coss `Input` with server-side validation (`flags.validate_expression` Op, debounced 300 ms) — Monaco is never loaded for these.
- As built (Milestone B, #101): `apps/web/src/components/scripts/code-editor.tsx` is the lazy Monaco chunk (via `editor-loader.tsx`); it bundles `@ket/script-types/index.d.ts` (`?raw`, the version the server builds) as an extra lib and adds the project overlay `env_d_ts` of `script_types.generate` as `file:///.ket/env.d.ts`, so the browser never fetches types elsewhere (decided: no separate `script-types` files endpoint; npm-import `.d.ts` files are not loaded yet). Files are the git tree of `scripts/<slug>/` on the picked branch (`git_trees.get` + `git_blobs.get`); Save is `git_commits.create` with `parent` = the branch head (an env branch deploys or opens a deploy request); Deploy and Test first build the editor files (`script_versions.create`, deduped by tree, `script_versions.get wait_ms`), then `scripts.deploy` or `scripts.test` by `version_key` `scv_<id>:<sha12>:<env_id>` (undeployed code, no capabilities). Build diagnostics become markers. The diff view renders `script_versions.diff` patches (no Monaco diff editor: version sources are not served). Test logs come back in the `scripts.test` answer (no `job:<id>` channel yet).
- Added (Milestone F, OXU-329): Op `script_versions.npm_types` serves the `.d.ts` files of a version's pinned npm imports (esm.sh `X-TypeScript-Types`, referenced declaration files followed on the same origin, cached in `script-deps/` like the modules; 300 files / 8 MB / 30 s) laid out as `node_modules/<pkg>/…` with a synthetic `package.json`; the editor adds them as extra libs for the newest ready build, so bare npm imports type-check. `script_versions.files` returns a version's sources, so the version page diff is Monaco's side-by-side diff editor (unified patches stay as a view). On a free branch the editor previews which branch flags of the env route it (`flags.list`, scope globs and variant `scripts[slug] ?? base`, 03 §21.7) or says none does, linking to the flags. Monaco's token theme is derived from the design tokens (`components/editor/theme.ts`) and follows light/dark. Live channels (`tail:<env>:invocations`, `job:<id>`, `deploy:<env_id>`, `env:<env_id>`) still wait for `/socket`; agent help in the editor waits for the agent track.

Added (R-37, 18 §13.1): the test runner panel lists every entry point of the unsaved code with per-kind forms, saved cases and run-for-real for deployed jobs and schedules; the Jobs page gains schedules and an "Add schedule" sheet (18 §13.2). Added (R-38, 19 §13): a UI Kit area (`/:org/:project/:env/ui-kit`). Added (R-39, 20 §9): a Polyfills section in the env AI settings, a Polyfills tab (Inherit, Disabled, Custom) on the catalog model sheet, polyfill chips and helper calls in the request log, and a polyfill override panel in the playground. Added (R-40, 21 §16): observability kinds with capability matrices and push guides, install tabs for pull, federation, backfill and forwarding, the forward rules editor with preview, env observability settings (store mode, query APIs and connect snippets, product metrics, SDK tracing), trace/log/metric tiles and dashboard templates (21 §7), Sharing and the Peering inbox in org settings, and Ket peers.

### 2.5 Information architecture — page map

URL scheme: `/:org/:project/:env/<area>/…` using slugs. Reserved first segments (cannot be org slugs): `login signup logout forgot reset invite verify sso oauth device setup account admin api i f c p ai mcp socket assets s docs llms.txt llms-full.txt _shell.html _health .well-known approve`. Environment switch keeps the sub-path when the resource is project-level (flags, scripts), and goes to the area index otherwise. `P` = project-level definition, `E` = environment state.

As built (Milestone B, #98): `Ket.Tenancy` rejects the reserved org slugs that are valid slugs (plus `ofrep`), the project slug `settings` (the `/:org/settings` area) and the env slug `agent` (the `/:org/:project/agent` area). The shell routes are `/login`, `/logout`, `/account/{profile,security,appearance}`, `/:org` (projects), `/:org/:project` (to the last-used env, else production, else the first; `ket:last-env`), `/:org/:project/:env` (overview from `events.volume`); nav areas whose page is not built yet resolve to a placeholder (`$org.$project.$env.$`, `$org.settings.$`), and an unknown org/project/env or one the member cannot see is the same 404. The sidebar lists only areas with Ops today and hides those the member's permissions do not cover; AI, reliability, feedback, compliance, experiments, policies, marketing and the agent join with their tracks. The env switch rule keeps the sub-path for `flags scripts configs computed behavior properties debug-artifacts settings events/definitions ai/models ai/prompts`, else goes to the area index (`events/*`, `ai/*`, `messaging/*`, `compliance/*` count two segments). The palette also lists every Op by name once the member types, opening an "Run an Op" dialog (JSON input, scope ids prefilled).

As built (Milestone F, #98 rest / OXU-323): the shell follows `apps/web/DESIGN.md` and is responsive (replacing the desktop-only 1280 px minimum): a 224 px sidebar with the org/project switcher and the env pill on top, collapsible to a 56 px rail with `[` (choice in `ket:panel:sidebar`, a rail by default below 1024 px), a left drawer below 768 px, and a 48 px top bar with the breadcrumb (Org / Project / Env / Page), page actions (`<TopBarActions>`) and Cmd+K. The env overview leads with a KPI strip (events, AI requests, AI spend; value, delta vs the previous period, sparkline) whose selected tile (`?metric=`) drives one chart with the previous period dashed, over a URL range (`?range=` 1h/24h/7d/30d/90d), then top events, top unresolved issues and the project's recent activity (`audit.list`). Tables remember column visibility and density in `ket:grid:<id>`. Shared building blocks and the screenshot harness are listed in DESIGN.md.

As built (Milestone B, #101): the automation pages are `/scripts` (list, live deployment per env, hooks with code, capture rate and egress settings), `/scripts/$scriptId` (editor with `?branch=`, file tree, test/replay panel, deploy dialog), `/versions`, `/versions/$versionId` (`?against=`), `/deployments` (canary stats, set share, promote, roll back), `/invocations` (filters, live tail by 2 s polling until `/socket`, detail with logs, span waterfall, capture and replay; log search), `/hooks` (registry split sync / `.background`, per-hook counts and p50, breakers with reset, registry reload, Elixir hook modules: build, load, unload, dry-run, delete), `/jobs` (script schedules: pause, run now; dead letters: retry, delete), `/configs`, `/secrets` (set, rotate with revoke, reveal, delete), `/connectors`, `/connectors/$connectorId` (env config, test, query console), `/deploy-requests`, `/deploy-requests/$requestId` (changes with diff, capability diff, approve / reject / withdraw) and `/settings/git` (clone URL, env branches with ahead and promote, branches, protection, history, linked remotes with sync).
As built (Milestone B, #103): until issues (#87) exist the Reliability area is `/crashes` (raw occurrences from `crashes.list`: newest first, filters level/platform/release/from/to in the URL, keyset "Load more", users shown only with `pii:read`) and `/crashes/$crashId` (`crashes.get`: exception chain outermost first, `<StackTrace>` crashing frame first with an "only app frames" switch and source context, threads, breadcrumbs, contexts, tags, request, extra, debug images, the attachment list, raw JSON with copy); the issue pages later link to the same occurrence view. `/settings/crashes` edits the env's attachment limits in MiB (`crash_settings.get`/`.update`, read-only without `crashes:admin`) and shows each edge node's spool (`crashes.spool_status`, only for members with org `instance:read`). Attachment downloads (`attachments.get`, #89), issues/releases/debug artifacts, the overview crash-free %, "Before the crash" and "Flags at crash time" wait for their track-E Ops.
As built (Milestone B, #155): `/sql` is the SQL editor and the home of SQL insights: Monaco (lazy chunk `components/sql/sql-editor`, base worker only) with completion from `sql.schema` (views, columns, `properties.<key>` / `user.properties.<key>`, `inCohort`, KetQL variables), a schema browser with sample values (`sql.column_values`), KetQL/ClickHouse dialect, estimate (`sql.estimate`), translated SQL (`sql.translate`), async runs (`sql.query` with `async`, polled through `sql.query_result` with progress, `sql.query_cancel`), error markers from `details.line/column`, history (`sql.history`, paged), CSV/JSON download (`sql.download`), inputs for typed `{name:Type}` params and the `{date_from}`/`{date_to}`/`{interval}` variables, a table (virtualized) or uPlot line/bar view, and save/update/save-as/delete of SQL insights with an optional view name (`insights.*`, kind `sql`). A saved one opens at `/sql?insight=ins_…`, so the insights pages (`/insights/new?kind=sql`, the list) can link there. The editor text and dialect are a per-env local draft (`ket:sql:draft:<env_id>`, written 500 ms after the last edit; allowed `localStorage` keys add `ket:sql:draft:*`). The page needs `pii:read` as well as `sql:read` (raw rows); a superseded run or leaving the page cancels its ClickHouse query. Transforms, view tiles, dashboard variables, the `{filters}` variable editor and `options_query` params wait for their backends (transform deploys on the sandbox pool, dashboards).

**Global / auth**

| Route | Screen | Tier |
|---|---|---|
| `/login`, `/signup`, `/forgot`, `/reset/$token`, `/verify/$token` | email+password, magic link, OAuth buttons, passkey | v1 |
| `/invite/$token` | accept org invitation | v1 |
| `/sso/$orgSlug` | SSO start (OIDC v1, SAML later) | v1 |
| `/oauth/consent` | MCP/OAuth client consent (scopes, projects) | v1 |
| `/approve/$proposalId` | approve or reject an MCP client's confirmation-gated call (07 §4.7) **[added]** | v1 |
| `/device` | CLI device-code approval (`ket login`) **[added]** | v1 |
| `/setup` | first-run wizard (setup token, instance admin, SMTP test, first org/project, SDK snippet) **[added]** | v1 |
| `/account/profile`, `/account/security` (password, 2FA, passkeys, sessions), `/account/tokens` (PATs, same grant editor as org API keys), `/account/notifications`, `/account/appearance` (theme, locale, density) | member settings | v1 |
| Command palette (overlay) | navigation, entity search, Op actions | v1 |
| Agent panel (overlay, right sheet) | §2.9 | v1 |

**Org** (`/:org`)

| Route | Screen | Tier |
|---|---|---|
| `/:org` | projects list, org activity | v1 |
| `/:org/settings/general` | name, slug | v1 |
| `/:org/settings/members` | members, invitations, roles | v1 |
| `/:org/settings/roles` | custom roles | v1 |
| `/:org/settings/teams` | teams (SCIM groups map here) | later |
| `/:org/settings/api-keys` | API keys (replaces service accounts): `sat` keys with a grant-matrix editor (rows = permissions or roles, columns = projects/envs, plus name-pattern matchers), expiry (default suggestion 90 d, "never" allowed), IP allowlist, surfaces (REST, MCP, git), rotate with grace, usage by Op/surface/IP, `exceeds_creator` warnings (R-19) | v1 |
| `/:org/settings/security` | enforce 2FA, session lifetime, IP allowlist | v1 |
| `/:org/settings/sso` | OIDC/SAML connections, verified domains, enforcement, JIT | v1 / later |
| `/:org/settings/scim` | SCIM tokens, group→role mappings | later |
| `/:org/settings/ai-providers` | org-level AI providers (create, edit, rotate key, delete; `ai:admin` at org scope; 04 §4.1), with the projects that override or disable each | v1 |
| `/:org/settings/audit` | audit log explorer (filter by actor/op/resource; agent runs linked) | v1 |
| `/:org/settings/mcp` | connected MCP clients, revoke | v1 |
| `/:org/settings/integrations[/$integrationId]` | org-level integrations (notification channels, Grafana, OTLP sinks, automation tools): catalog, forms from each kind's schema, test, health, runs, inbound URL (12 §2.6, R-30) | v1 |

As built (Milestone F, #109): `/oauth/consent` is a standalone card like `/login` (the app's name and host with how it is identified, a warning for self-registered apps, an org picker that blocks orgs whose client allowlist excludes the host, all projects or chosen environments, read-only, the scopes as sentences with the ones the member does not hold struck through) over `GET /api/v1/oauth/consent` and `POST /api/v1/oauth/decision`; `/approve/$proposalId?org=` shows the gated Op, where it runs, its arguments and dry run, the policy and expiry, with Approve/Reject and an optional note (`proposals.*`); `/:org/settings/mcp` lists connected apps (everyone's for `mcp:admin`) with revoke, the pending proposals, and the confirmation mode and client host allowlist (`mcp_settings.*`). `approve` joins the reserved first segments. The F screenshot harness (`e2e/shots.spec.ts`) is not on this branch, so these pages have Vitest coverage only.
| `/:org/settings/webhooks` | org-level webhook endpoints (`member.*`, `project.*`, `environment.*`), delivery log, replay (OD-84) | v1 |
| `/:org/settings/shares` | all public links/embeds in the org: owner, target, expiry, last viewed, revoke (§2.14) | v1 |

As built (Milestone B, #146): `/:org/settings/api-keys` lists `sat`, `sk`, `pk` (and members' `pat`) keys through `keys.list` (filter by kind, show revoked), creates them with the grant matrix (rows: a built-in role, `<resource>:*` or a permission from the generated catalog `PERMISSIONS` of `src/lib/api/ops.gen.ts`; columns: everywhere, each project with all its environments, each environment; per row one name matcher with comma-separated globs), IP allowlist, surfaces (REST, MCP, git, SDK endpoints) and expiry (30 d, 90 d suggested and preselected, 1 y, a date, never; `pat` cannot pick never), shows the token once with copy and REST/git/MCP usage hints, rotates with a grace choice (none, 1 h, 1 d default, 7 d, 30 d) and revokes. A key's detail dialog edits name, description, grants (shrink only), IP allowlist and surfaces (only changed fields are sent), and has Usage (`keys.usage`: window 24 h/7 d/30 d/90 d, rotation family on/off, totals, calls per hour in uPlot, calls by Op, calls by Op × surface × IP paged), Audit (`keys.audit`) and Check (`keys.check`) tabs. `/account/tokens` is the same screen per org filtered to the member's own `pat` (`keys.list member_id`); orgs where the member lacks `keys:read` say so (self-service tokens for members without `keys:*` are not built: the keys Ops need `keys:read`/`keys:write`).

As built (Milestone F, #145 rest): self-service personal tokens. An Op may declare the optional `Ket.Op` callback `self_service?/3`, which `Ket.Ops.authorize/4` consults only after the permission check fails. The keys Ops use it so that any active member of the org, from a key-less dashboard session (never from a token: a `pat` cannot self-serve, so a narrow or org-bound token cannot mint, rotate or widen pats), can, without `keys:*`, `keys.create` a `pat` (the creator ceiling still caps its grants), `keys.list` with `kind: "pat"` and `member_id` = itself, and `keys.get`/`update`/`rotate`/`revoke`/`usage`/`audit`/`check` on its own `pat`s. Every other call still needs `keys:read`/`keys:write`, so `/account/tokens` must send `kind: "pat"` with the member's id.

**Project/env home and settings** (`/:org/:project/:env`)

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/` | overview: events/day, active users, crash-free %, AI spend, flags changed, deploys, onboarding checklist; a customizable view (15 §5) | E | v1 |
| `/settings/general` | name, timezone | P | v1 |
| `/settings/environments` | list, create, kind, retention, protection (approvals), opt-in read-only link to another env's users (OD-31) | P | v1 |
| `/settings/clients` | clients (`server`, `web`, `ios`…) + SDK snippets | P | v1 |
| `/settings/keys` | `pk`/`sk` keys, allowed origins, rotation, "last deprecated API call" per key (§3.2) | E | v1 |
| `/settings/git` | repo clone URL `https://<host>/<org>/<project>.git`, branches (env branches marked protected, ahead/behind deployed), protected patterns, linked remotes (GitHub/Gitea/GitLab: URL, token secret, branch map, auto-deploy, sync status), credential help (login password unless 2FA/SSO is required, else an API key) (03 §21); **Source** (R-32, 14 §8): Ket-hosted or forge primary (forge integration, repository, branch → env map, write-back mode, protected-branch behaviour), migration both ways with progress | P | v1 |
| `/deploy-requests`, `/deploy-requests/$requestId` | pending deploys from pushes, dashboard deploys, remotes and branch routing: commit, script diff, capability diff, approve/reject by a second member (03 §21.4) | E | v1 |
| `/settings/integrations[/$integrationId]` | project/env integrations with per-env overrides: channels, n8n/Node-RED/Activepieces/Windmill, Prometheus/Loki/Tempo, analytics and crash imports (live status, cursors, backfills), Cap, Uptime Kuma, Sentry/GlitchTip; connectors listed under Databases (12 §2.6, R-30) | P | v1 |
| `/settings/danger` | transfer, delete project/env | P | v1 |

**Analytics**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/insights` | saved insights list | P/E | v1 |
| `/insights/new?kind=trends\|funnel\|retention\|paths\|stickiness\|lifecycle` | insight builder | E | v1 |
| `/insights/$insightId` | insight view/edit, annotations | E | v1 |
| `/annotations` | chart annotations: filters, bulk hide, show and delete, open the marked range (22 §22) | E | v1 |
| `/settings/annotations` | automatic annotation kinds, their environments, retention (22 §19) | P | v1 |
| `/dashboards`, `/dashboards/$dashboardId` | dashboard grid, tile refresh, share link / embed (§2.14); tile types insight, text, stat and view; dashboard variables (02 §10.9); inline query and widget tiles, area views, private dashboards, shared pins, export (15 §5–§6) | E | v1 |

As built (Milestone B, #99): `/insights` lists saved insights (kind filter, search, duplicate, delete with confirm), `/insights/new?kind=…&q=…` is the builder with its AST mirrored into `?q=` (a link reopens a half-built insight), `/insights/$insightId` edits a saved one (save, save as, delete); kinds are tabs (trends, funnel, retention, paths, stickiness, lifecycle, correlation) with every AST option of 02 §10.3 (maths with properties, per-series and global filters including cohorts and groups, breakdowns, formula, cumulative/smoothing, compare and `compare_to`, funnel order/window/viz/exclusions/attribution, retention type/periods/brackets/cumulative, paths start/end/types/cleaning/groupings/exclusions/window/edge weights/funnel mode, correlation type/props/exclusions/thresholds, sampling, group aggregation). Edits re-run after 300 ms; the query is sent with `async: true, wait_ms: 2000` and a returned query handle is polled (`insights.query_result`, 250 ms → 1 s) for progress, with Cancel (`insights.query_cancel`, also on unmount or a changed AST). The toolbar shows `meta` (cached, computed at, ms, rows read, rollup, sampling), Refresh (`refresh: true`), the env cache per node (`insights.cache_stats`) and Clear (`insights.cache_clear`, confirm). Trend points, funnel steps (reached / dropped off) and retention cells become cohorts (`cohorts.create_from_insight`); correlation rows can be excluded in place. A saved AST insight stores the chart type in `query.viz` (02 §10.9); SQL insights are shown read-only with their `insights.run` result until #155. `/web` (`insights.web`, `insights.web_live` every 15 s, `insights.release_adoption`) and `/revenue` (`revenue.query`, every metric, currency from `revenue_settings.get`) are built on the same components. Dashboards (`dashboards.*`) have no server side yet, so `/dashboards` stays the shell placeholder.

As built (Milestone F, OXU-325/337): the insights area follows `apps/web/DESIGN.md`. `/insights` and `/dashboards` share Insights / Dashboards tabs; both lists are `DataGrid`s (kind chip and search in the URL, row menu: open, add to dashboard, duplicate, delete) and a SQL insight's row, link and `/insights/$insightId` open `/sql?insight=<id>`. `/dashboards/$dashboardId` is a 12-column tile grid (one column below `lg`, stats two by two): tiles `insight` (the saved insight drawn at the tile size; funnels as a bar list), `stat` (a trend's total with the previous period's delta and a sparkline, a funnel's conversion, a SQL result's first number), `text` (markdown) and `view` (until transforms run, the SQL insight's untransformed table with a note). Every tile loads, fails and retries on its own; its menu opens the insight, refreshes, resizes (S/M/L/full), moves earlier/later and removes it (Undo toast). The header holds dashboard filters (added to every AST tile's filters, bound as `{filters}` in SQL tiles), the range and interval (range in the URL), "Save as default" (`dashboards.variables_update`) when they differ from the saved ones, Refresh all and Add tile (insight as chart or number, text). Layout changes are optimistic with rollback (`dashboards.layout_update`). `/sql` gained a `{filters}` editor (the insight filter builder), "Add to dashboard", and moved "Run without cache" into a menu beside Run. Not built (no backend yet): transforms on the sandbox pool, reports, insight alerts, annotations, public links/embeds, the heatmap kind.

As built (owner request, 2026-12-01, `feat/sql-dash-actions`): **SQL chart → insight / dashboard.** The `/sql` Chart tab's control row ends with "Save as insight" (the save dialog, storing the chart as drawn, the default one included, in `query.viz`; the page then opens the insight at `?insight=`) and "Add to dashboard…" (the add-to-dashboard dialog: for an unsaved query it asks an insight name, saves it with `insights.create`, then adds the tile; the toast's Open goes to the dashboard). With a saved insight open the row shows "Unsaved chart" when the chart differs from `query.viz`, Reset (back to the saved chart) and Save (`insights.update` of the viz alone; the query text keeps the header's Save); adding to a dashboard with an unsaved chart gives the tile its own `viz`. **SQL tile charts.** A SQL insight tile's menu has "Edit chart…": the same `ChartControls` over the tile's `insights.run` result, a live preview, unsaved state, Reset and Save, which writes the insight's `query.viz` (every tile and the editor show it) and drops a tile `viz` override. **Action tiles.** Tile type `action` (`Ket.Insights.Dashboards.Action`): `{"type": "action", "title"?, "action": {"script": slug, "job": name, "label"?, "icon"? (a Lucide name of the picker's set), "style"?: default|outline|destructive, "confirm"?: bool (unset: the env's `confirm_changes` switch), "params": [{name, label?, type: text|number|boolean|select|date|user|json, required?, default?, options? (select)}] (≤ 20)}}`, default size 3×2. The tile shows a small form and the button; a run is Op `dashboards.run_action {env_id, id, tile_id, params}` (`POST /api/v1/environments/:env_id/dashboards/:id/tiles/:tile_id/run`, permission `jobs:write` plus `insights:read`, risk write, audited with tile, job, args, status and `inv_id`). The params become the job's args (declared names only, defaults filled, required and types checked, `invalid_input` otherwise) and the run goes through `Ket.Scripts.Dispatch.run_job/4` on `jobs.run:<job>` of the named script, the path the crash alert's script action already uses (12 §4.3), in the Op's `prepare/3` (outside the write transaction) and awaited, so the tile shows Done with the job's return value, or the failure status, with "View invocation" (`/scripts/<slug>/invocations?inv=<inv_id>`; `run_job` takes the caller's `inv_id`). Why `jobs.run:<name>` and no new hook family: a button press is a named, durable unit of work with args, which is exactly the built always-durable trigger family (17 §3.4); it already has the Test panel, schedules and dead letters (18), and 17 §5.11 plans no dashboard-action family, so a new one would duplicate it. `jobs:write` is the existing permission for running jobs (no run-level scripts permission is needed); a viewer without it sees the button disabled with a tooltip. The editor ("Add tile → Action…", "Edit action") picks the job among the env's `jobs.run:*` handlers (`script_handlers.list`). Not built: a queued (non-awaited) run for jobs longer than the request timeout, and the job's thrown message in the tile (the status shows; the invocation has the details).
| `/insights/new?kind=sql` | SQL insight: KetQL editor, params, viz picker, optional transform (editor + test on the sandbox pool) (02 §10.9) | E | v1 |
| `/reports`, `/reports/$reportId`, `/reports/$reportId/runs/$runId` | scheduled reports: source, schedule, delivery, narrative toggle; frozen runs, shareable by public link (02 §10.9) | E | v1 |
| `/events/live` | live tail (§2.7) | E | v1 |
| `/events/explore` | raw event explorer (DataGrid server mode, filters, columns) | E | v1 |
| `/events/definitions`, `/events/definitions/$name` | event registry, descriptions, PII tags, allow/deny | P | v1 |
| `/properties` | property registry, types, PII | P | v1 |
| `/users` | user list (filters, cohorts) | E | v1 |
| `/users/$userId` | profile: properties, devices/OSes, sessions timeline, events, User Store entries, computed values, behavior panel (vector top dims, cluster, policy assignments with explain), flag evaluations with per-user overrides (visible + editable, audit-logged, OD-53), AI conversations, feedback, crashes, consent; DSR actions. PII fields masked for members without `pii:read` (OD-26) | E | v1 |
| `/cohorts`, `/cohorts/$cohortId` | static/dynamic cohorts | E | v1 |
| `/groups`, `/groups/$groupId` | B2B group analytics | E | v1 |
| `/web` | web analytics (pages, referrers, UTM, vitals); a customizable view (15 §5) | E | v1 |
| `/sql` | SQL editor over own data; Builder tab (visual query builder) and agent help (15 §7–§8) | E | v1 |
| `/alerts`, `/alerts/$alertId` | insight alerts, digests; tabs Rules (ops alert rules with live preview), Incidents (all sources, ack/resolve) and Settings (default routes, quiet hours) (12 §4.6, R-30) | E | v1 |
| `/traces`, `/traces/$traceId`, `/logs` | OTLP traces list and waterfall, logs search with live mode; metrics are an insight source (12 §6.4, R-30) | E | v1 |
| `/requests`, `/requests/$requestId` | last kept requests with filters and id lookup, Settings tab (percentage, KEX expression, TTL); flamegraph/waterfall with critical path, cached and post-response markers, links to the handlers' own records (13 §19, R-31) | E | v1 |
| `/attribution` | UTM / attribution reports (first/last/last non-direct touch, channel incl. AI Assistant) | E | v1 |
| `/attribution/campaigns`, `/attribution/landing-pages` | campaign (UTM campaign × channel) and landing-page dashboards (05 §13.3) | E | v1 |
| `/replay`, `/replay/$sessionId` | session replay | E | later |

As built (Milestone B, #100): `/users` (users.list: search by app user id, exact anonymous/app user id, `usr_` id or the `email`/`name` properties; user-property and cohort filters; "Save as cohort" makes a dynamic cohort from the filters), `/users/$userId` (tabs: overview with profile, properties edited through users.set_properties, devices, activity chart and event counts; events timeline; identities with distinct ids, merged ids, merge and unmerge; User Store; cohorts; groups; computed values with edit; behavior vectors; per-user flag overrides with set/clear), `/events/explore` (events.list, window, names, event/user/cohort filters, bots, context and property columns kept in `ket:grid:events-explore`), `/events/live` (the `events.tail` SSE route with server-side filters, 10k-row buffer, pause, per-frame render), `/events/definitions[/$name]`, `/properties` (PII policy edited inline), `/events/warnings` (ingest.list_warnings), `/cohorts` (list, new from rules, CSV import, duplicate, delete), `/cohorts/$cohortId` (rules editor with match all/any and user/behavior/cohort rules, static CSV replace/append, refresh, size history, members, a CSV export of every page with chosen properties), `/groups` (type picker with display names, groups with key search and group-property filters, property keys), `/groups/$groupType/$groupKey` (the plan's `/groups/$groupId`: properties, users, latest events) and `/user-store` (find a user, browse/edit keys, read one key). Charts are uPlot with the numbers in a visually hidden table. The insight pages reuse `SaveCohortDialog` with an insight source (cohorts.create_from_insight). AI conversations, feedback, crashes, consent and DSR actions on the user page wait for tracks D/E.

As built (Milestone F, OXU-327): every page above is redesigned to `apps/web/DESIGN.md` (DataGrid lists, PageHeader with avatar and facts on the user page, URL tabs, side panels). The user page gains AI conversations (ai_conversations.list by user), feedback (feedback.list by app user id, needs `pii:read`), crashes (crashes.list now filters by `user_id`), privacy (consent_records.list history and current decision, data subject requests through dsr.list, which now filters by `user_id`/`app_user_id`, and dsr.create access export or erasure after typing the label), experiments the user is in (running experiments with flags.evaluate, no exposure recorded) and policy assignments with policies.explain on the behavior tab. Marketing entry points (journeys, broadcasts to a cohort) and agent panel hooks stay with their tracks.

**Reliability**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/issues` | issue list (status, release, assignee, frequency sparkline) | E | v1 |
| `/issues/$issueId` | stack trace, breadcrumbs, tags distribution, occurrences, releases, assign/resolve/ignore, linked feedback | E | v1 |
| `/issues/$issueId/occurrences/$crashId` | single crash with full content, attachments | E | v1 |
| `/releases`, `/releases/$releaseId` | release health, new issues, regressions; source badge, notes, commits and forge link for releases imported from a forge, suspect commits on new issues (14 §5, R-32) | E | v1 |
| `/debug-artifacts` | source maps, dSYM, ProGuard uploads | P | v1 |
| `/performance` | traces/web vitals | E | v1 |
| `/monitors` | uptime/cron monitors | E | later |
| `/logs` | logs | E | later |

**Feedback**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/feedback`, `/feedback/$feedbackId` | inbox, triage, link to user/issue | E | v1 |
| `/surveys`, `/surveys/$surveyId` | survey builder, targeting, results; Source tab: link a Google Forms/Typeform/Tally/Jotform/SurveyMonkey/Formbricks/LimeSurvey/Fillout form, question mapping, import runs, per-user link builder (14 §12, R-32) | E | v1 |
| `/satisfaction` | satisfaction estimates vs actual feedback, by model/alias | E | v1 |
| `/settings/registries` | platforms, device types and feedback sources: built-ins plus project entries (key, label, icon, category), unregistered values seen with one-click add (01 §4.8) | E | v1 |
| `/settings/feedback` | widget kinds, AI triage toggle (env), and configurable sentiment options (value, label, icon, score; reorder; preview; validation per 06 §3.6) edited as the **project default**, with a per-env "override this list for <env>" toggle (whole list; clearing returns to the project default; the effective source is shown) | P+E | v1 |

As built (Milestone E, OXU-224): `/feedback` (inbox: status tabs, search, kind, source, sentiment, AI-triage and assignee filters in the URL, removable cluster/survey/tag scopes from links, bulk status and assignment through `feedback.bulk_update`, "Run AI triage" via `feedback.triage`), `/feedback/$feedbackId` (message, the 1 h screenshot link, AI triage fields, links to the crash, user, cluster and survey, metadata; a triage panel for status, assignee, priority, category, tags and re-classified sentiment through `feedback.update`), added `/feedback/clusters` (AI clusters by status: rename and summary, close/reopen, a hand-set issue link), `/surveys` (list, archived tab, new from an NPS/CSAT/CES/open template), `/surveys/$surveyId` (results tab: responses, NPS with promoters/passives/detractors, CSAT, averages, answer distributions, stored sentiment counts with removed values greyed; question builder with reorder, choices, scale and labels and the per-question sentiment option override; targeting tab: status, KEX condition, percentage and window per environment, activation in a production env confirmed; archive and delete) and `/settings/feedback` (the sentiment option editor with inline validation and a preview including the thumbs pair, project default or env override, reset to built-in; widget fields at project scope; AI triage, daily cap and cluster threshold at env scope; the `@ket/js` / `@ket/react` widget snippet). Crash pages gain a Feedback tab (`crash_id`) and user pages one when the member has `pii:read` (`app_user_id`). No new read Op was needed. `/satisfaction` and `/settings/registries` are not built here.

As built (owner item 3h, 2026-12-01): the Questions tab of `/surveys/$surveyId` is a full-width editor (after Tally, Typeform and Formbricks) beside a sticky live preview (from 1280 wide) that renders the real `@ket/ui` survey renderer with the env's widget look and follows the open question. Questions are a drag-reorderable list (handle, or the arrow keys on it), one open at a time: the prompt edited inline (a growing one-line box), the type select with icons and Required on one row, then per type the scale (rating 2–10, numbers or stars) and end labels, or the choices (drag, the label with its value derived and shown in mono behind a click, Other with a text field, None of these), and behind chips the logic rules ("If [is at least] [9] → [question / End of survey]"), the question's own sentiment options and an open-text placeholder; the id is derived from the prompt while the question is new and shown as a mono chip that turns into an input; `⋯` duplicates, moves or deletes. "Add question" is one menu of the types with icons; a sticky save bar (Discard, Save survey) shows while there are changes. The header's "Take test survey" opens the renderer in a dialog against this env and stores the answers through `surveys.submit_test`; the Results tab's Responses card has a "Test responses (n)" switch that adds them (`include_test`).

As built (widget studio, #298, owner 2026-11-30): added `/settings/widgets`. Tabs for the feedback widget, the crash dialog and the consent banner; one scope switch in the header (Project default | <env>) with a live fact line naming what the env inherits, and per section "Inherited" or "Set for <env>" with "Use project default". The editor (440 column) sits beside a sticky live preview that renders the real `@ket/ui` widgets in an inert, transformed frame on a light and a dark sample page, rebuilt as you edit, with Dialog/Button and language switches. Sections: Look (theme, accent, background, contrast, radius, font, "Powered by", and behind More the z-index and CSS variables), Button (position, offset, text and icon picker, icon only, size), Fields (kinds as a chip list with drag and arrow-key reorder; the sentiment option rows with a drag handle that arrow keys move, an emoji/icon picker, the label, the value derived from the label for new options and shown in mono behind a click, a 0–1 slider in hundredths with a dot decimal; email and screenshot switches; the consent text behind a chip) and Texts by locale (built-in text as placeholder, any BCP 47 tag). A save bar sends only the changed keys. "Get code" opens snippets for a script tag (esm.sh), npm `@ket/js`, `@ket/react` and Next (`@ket/next/client`) with the env's public key (a pk's prefix, or a new pk created there with its full token) and an optional "Pin the look in code"; the mobile SDKs have no widgets, so no mobile tab. `/settings/feedback` keeps AI triage, daily cap, cluster threshold (env) and the survey cooldown (project) and links to the studio; the dashed preview box and the helper paragraph are gone (the removal note shows only when a stored option was removed).

**Flags & experiments**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/flags` | flag list across envs (status per env matrix) | P+E | v1 |
| `/flags/$flagKey` | variants, payloads (P); rules, rollout %, incremental schedule, expression rules, script toggles, `policy` rules (E); exposure chart; code snippet. Branch flags: scope selectors, priority, per-variant base branch and per-script overrides, `branch_missing` per env, effective routing preview for a user (03 §21.7) | P+E | v1 |
| `/flags/$flagKey/history` | change history (audit-backed), revert | E | v1 |
| `/flags/$flagKey/approvals` | pending change requests | E | v1 |
| `/experiments`, `/experiments/$experimentId` | setup, metrics, results (Bayesian/frequentist, CUPED) | E | v1 |
| `/behavior`, `/behavior/$spaceKey` | behavior spaces: features, transform, PCA/clusters, model versions, recompute status (02 §9.6) | P+E | v1 |
| `/policies`, `/policies/$policyId` | behavior policies: candidates, targets editor, explore/holdout presets (Conservative, Balanced, Aggressive) or custom shares, `delta_source` with a "possibly biased (observational)" badge, learning state per variant, delta heatmap (dims × variants), assignment shares, experiment results, halt banner (05 §8.6) | E | v1 |

As built (Milestone B, #102): `/flags` has three views (`?view=config` = json flags as remote config, `?view=stale` = `flags.stale_report` with archive), search, archived flags, a create dialog (key from the name, every value type, enum members) and per row the kill switch for this env plus each other env's on/off (`flags.list` per env). `/flags/$flagKey` is a layout (name, key, type, locality badge, kill switch with no dialog, also in production) with sections as sub-routes: targeting (index: off variant, prerequisites, individual targets inline ≤ 1,000 or uploaded in 10,000-id chunks through `flags.upload_targets`, ordered KEX rules with `flags.validate_expression` on a 300 ms debounce and an expandable Monaco KEX editor, variant or rollout + weights for each rule and the default, `bucket_by`, the four switches; a draft saved through "Review and save" = `flags.dry_run` with sample users/contexts, then `flags.update` with the changed fields only; a newer version saved elsewhere keeps a dirty draft and says so), `/variants` (typed values, enum members, json value schema; removing a variant asks first), `/explain` (`flags.explain` for a user or context with the step trace; set/clear a user's override), `/environments` (state per env, `flags.diff` other_env_id, `flags.copy_state` after a dry run), `/history` (state and definition revisions, diff against the previous or the current version, `flags.restore_revision` after a dry run), `/usage` (daily exposures per variant from the added `flags.exposures`, uPlot with a table view, code references from `flags.code_refs`, the SDK snippet) and `/settings` (definition fields, rename, archive/restore). Incremental schedules, guarded rollouts, scheduled changes, approvals, `policy` rules and branch flags wait for their Ops. `@/lib/api` now sends Ops through the generated `@ket/api` client (`ApiError` keeps its shape; the session routes stay hand-written), so `apps/web` builds after `@ket/api` (`turbo run build --filter=web`).

As built (Milestone F, OXU-331): the flags area follows apps/web/DESIGN.md. `/flags` adds `?view=rollouts` (every gradual rollout plan) and `?view=scheduled` (upcoming and past scheduled changes); the flag page's targeting tab has a sidebar with the env summary, gradual rollouts (steps or linear plan, guards, pause/resume/advance/cancel, halt banner), scheduled changes and the experiments on its rules; `/flags/$flagKey/overrides` lists per-user overrides; `/flags/$flagKey/approvals` lists change requests (`approval_requests.*`) with approve/reject. `/experiments` (status KPIs and chips), `/experiments/new` (five-step wizard with a power estimate), `/experiments/metrics`, `/experiments/$experimentId` (readout verdict, trust KPIs, one table per metric on a shared interval scale) and `/setup`. `/policies` lists policies with shares and the observational badge and creates a draft from one space, candidate flag, conditioned target and preset (the full targets editor, caps and dim weights go through `policies.update`/the API); `/policies/$policyId` has the lifecycle actions, halt banner, arm shares, evaluation, candidates, targets, settings (preset switch), models and the delta heatmap (dims × variants). Still open: `policy` rules in the flag rule editor, branch flags (#160), crash-free rate by variant, agent-proposed diffs, KEX completions in the expanded editor and realtime invalidation over `/socket`.

**AI**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/ai` | overview: spend, tokens, cache hit %, latency, errors by provider/model/alias; a customizable view (15 §5.2) | E | v1 |
| `/ai/requests`, `/ai/requests/$requestId` | request log; detail with bodies (from object storage), routing decision trace, hook results | E | v1 |
| `/ai/conversations`, `/ai/conversations/$conversationId` | conversation timeline, model switches, satisfaction | E | v1 |
| `/ai/models` | model aliases (P) → mappings (E), usage descriptions for deciding, per-model raw-passthrough toggle (OD-57) | P+E | v1 |
| `/ai/providers` | effective provider set: project providers plus inherited org providers (badge "org"), override (create the same slug) and per-project/env disable of an org provider, baseUrl, apiType, per-env key fingerprint, `custom` conversion-script test panel, health | E | v1 |
| `/ai/routing` | decision model, fallbacks, retries, timeouts | E | v1 |
| `/ai/keys` | virtual keys, budgets, model allowlist | E | v1 |
| `/ai/prompts`, `/ai/prompts/$promptId` | prompt management | P | v1 |
| `/ai/guardrails` | PII redaction, moderation | E | v1 |
| `/ai/playground` | try a request through the proxy with routing trace **[added]** | E | v1 |
| `/ai/evals` | evals | E | later |
| `/ai/search-providers` | search engines with logos, per-kind settings and prices, chain order (fallback or merge), cache, test preview (R-34, 16 §10) | P+E | v1 |
| `/ai/tools` | Ket-handled tools and tool-call hooks by pattern with role badges, definitions, stats, Try panel (R-34, 16 §10) | E | v1 |

R-34/R-35 (16 §10): the request detail gains a rounds timeline with the tool calls between rounds; the models, alias, routing-rule, status and playground pages show Artificial Analysis, OpenRouter and Ket-measured numbers side by side with the sources' attribution (AA logo and link on every view of AA data); the integrations page lists benchmark sources with schedule, Refresh now and staleness.

As built (Milestone F, OXU-344 part 2, observability half): `/ai/requests` (ai_requests.list with URL chips for status, log level and the key/user/conversation/app scopes other pages link with, a model search, the time range, a 5 s live mode, a right-hand quick-look drawer; `/ai/requests/$requestId` shows route, timing split (Ket overhead, TTFT, rest), usage and cost incl. upstream and provider cost, and the redacted bodies from ai_requests.get_body; the stored row has no route_trace column yet, so the routing decision trace shows route_reason and attempts only), `/ai/spend` (ai_spend.current hour/day/week/month tiles, ai_spend.query stacked by alias, model, provider, key, user or app, top 5 + other, with totals per group linking to the filtered log), `/ai/conversations` and `/ai/conversations/$conversationId` (turn timeline with per-message satisfaction, the override editor), `/ai/satisfaction` (overview, estimator quality, settings in `?view=`), `/ai/prompts` and `/ai/prompts/$promptId` (template editor with cached-prefix markers and warnings, render preview, labels per env with rollback, version history), `/ai/playground` (1–4 targets side by side, save as prompt version, add to dataset, score with an evaluator; a decide tab on ai_decide.run), `/ai/evals` (runs, datasets, evaluators, online evals in `?view=`) with `/ai/evals/runs/$runId` (subject × evaluator comparison, results drill-down, cancel) and `/ai/evals/datasets/$datasetId` (items, CSV/JSONL import), `/ai/jobs` (batches, files, video jobs) and `/ai/status` (ai_status.get providers with breaker state and incidents, ai_endpoints.list 30-day uptime bars per target). Evals are built in v1, not later.

**Automation**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/scripts` | scripts list, hooks registered, active deployment per env | P+E | v1 |
| `/scripts/$scriptId` (`?branch=`) | editor (§2.4) with a branch picker (Save commits to the branch, Deploy commits to `env/<env>`), test panel, deploy | P | v1 |
| `/scripts/$scriptId/versions`, `/scripts/$scriptId/versions/$versionId` | versions, diff, rollback | P+E | v1 |
| `/scripts/$scriptId/invocations` | invocations log, errors, CPU, durations | E | v1 |
| `/hooks` | hook registry: which hooks have active code (sync and `.background` variants listed separately, R-5), class, deadline, breaker state | E | v1 |
| `/jobs` | durable jobs + script cron schedules; retry/cancel | E | v1 |
| `/configs` | config vars (`ctx.config`), per-env values | P+E | v1 |
| `/secrets` | secrets (write-only after creation) | E | v1 |
| `/connectors`, `/connectors/$connectorId` | app DB connectors (PG, Redis), test connection, scoping | E | v1 |
| `/computed`, `/computed/$computedId` | computed value definitions + browser | P+E | v1 |
| `/user-store` | User Store browser by user/key (OD-18; code name `UserKV`) | E | v1 |
| `/webhooks`, `/webhooks/$webhookId` | env webhooks + event destinations, delivery log, replay | E | v1 |
| `/exports` | warehouse exports | E | v1 |

**Marketing** (v1 unless noted)

| Route | Screen | Level |
|---|---|---|
| `/messaging/journeys`, `/messaging/journeys/$journeyId` | journey builder: a free canvas on `@xyflow/react` (05 §11.9): drag nodes from a palette that grows from its trigger (built-ins plus the env's custom script nodes), wire ports by hand, positions saved, a node settings side sheet (custom nodes get a form generated from their input schema with binding chips for variables), keyboard support, an undoable "Tidy up"; live stats per node and port; test mode with an n8n-style execution view (input/output per node run) | E |
| `/messaging/templates`, `/messaging/templates/$templateId` | template editor: Monaco with Liquid + MJML (or raw HTML when the MJML NIF is unavailable), live preview per locale (desktop/mobile/plain text) for a chosen user and sample vars, variable completion from the 05 §11.5.2 namespace, validation markers, test send; repo templates (source `repo`) open read-only with their path, commit per env and "Edit in the repo browser" | P |
| `/messaging/broadcasts` | one-off and recurring sends to a cohort, audience size and ETA | E |
| `/messaging/channels` | channel connections: the six email providers, script providers (form from their `configSchema`), webhook, Slack, Discord; test; push and SMS are later (R-28) | E |
| `/messaging/in-app`, `/messaging/in-app/$messageId` | in-app messages: kind, trigger, audience KEX, content with live preview in the SDK renderer, frequency, survey placement (`srv_`) | E |
| `/messaging/deliveries` | delivery log (status history, reason, provider id) filtered by user, template, journey, source (`messages.send`, journey, broadcast) | E |
| `/messaging/links` | tracked short links and referral programs: create, UTM builder, click and conversion stats | E |
| `/messaging/crm`, `/messaging/crm/$syncId` | CRM sync: destinations (signed webhook, HubSpot, Salesforce, Intercom, Twenty) with test, syncs (cohort, membership mode, property mapping, schedule), last run results and errors, preview (R-28) | E |
| `/messaging/preferences` | subscription topics, frequency caps, quiet hours, preference-center branding | E |
| `/offers`, `/offers/$offerId` | offer definitions (kind, constraints, eligibility KEX), grants and redemptions per source | E |

As built (Milestone G, #216 / OXU-389): the sidebar gains a Marketing section (journeys, broadcasts, templates, in-app, deliveries, links and referrals, offers, attribution, CRM sync, channels, preferences); journeys stayed a placeholder until #215 (G leftovers: list with status filter, pause, resume and archive, create dialog, and the builder at `/messaging/journeys/$journeyId`, 05 §11.9 as built). `/messaging/templates/$templateId` is keyed by template key and has Editor, Versions and Settings tabs: Monaco `liquid` per part (subject and preheader as inputs, MJML or HTML by `templates.capabilities` `mjml`, text, JSON) with completion from the capability namespace, markers from a debounced `templates.validate` (a "line N" in the message places it, else line 1; errors of other parts and warnings are listed), locales added as copies of the default, and a preview of the unsaved draft (`templates.render_preview`, a `usr_` id or app user id, sample vars and event as JSON) as desktop, mobile (375 px) or plain text in a sandboxed iframe on a white page; test send (`templates.send_test`) goes to the member for email or to a chosen connection; any version loads back into the draft. Repo templates open read-only with their files per locale, the commit `templates.get` reports for each env, and "Edit in the repo browser" (`/git?path=&ref=env/<slug>`). `/messaging/channels` builds every provider's form from its `config_schema` (write-only fields to `secrets`, `format: ket-secret` fields as a project-secret picker, a webhook connection picks an env endpoint), with the callback URL and `channels.test` in the drawer. CRM destinations reuse the same generated forms from the per-kind field lists. In-app previews call the SDK's own `render` (`@ket/js/in-app`, a tsconfig path, no new dependency) inside a `contain: paint` stage; survey and custom kinds show a note instead. `deliveries.list` gained `template_id` and `journey_id` (a journey or broadcast) filters for this page. Broadcasts schedule through a `dry_run` first (audience and ETA) with a repeat of daily, weekly or monthly as an rrule. Attribution pages keep range, goal event, model and grouping in the URL. Preference-center branding (G leftovers, #216): a Preference center section edits `messaging_settings.preference_center` (`logo_url`, an https image shown instead of the project name, and `accent_color`, `#rrggbb`), which `KetWeb.Preferences` already applied to the hosted preference and unsubscribe pages; the server validates both. Strings in `apps/web/src/messages/marketing.ts`.

**Compliance**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/compliance/consent` | consent config, banner snippet | E | v1 |
| `/compliance/requests` | DSR list, create delete/export, progress; Inbox tab for data request form submissions (verify, accept, reject, ask for information) (14 §15, R-32) | E | v1 |
| `/settings/compliance/requests` | data request forms: builder (request types, fields, verification, jurisdictions, content per locale, three-input theme, protection), server-rendered live preview, publish, Get code (14 §15, R-32) | P | v1 |
| `/compliance/retention` | retention per data kind | E | v1 |
| `/compliance/pii` | PII tags, hashing/dropping policy | E | v1 |
| `/compliance/legal` | legal documents (R-41, 22 §27): documents, templates, signatures, sub-processors, RoPA, policies, request pages, settings | E | v1 |

As built (Milestone E, OXU-229): `/compliance/consent` adds the consent proof ledger (`consent_records.list`, filters source/region, the user filter only with `pii:read`); `/compliance/pii` holds IP/geo/UA handling (`privacy_settings.*`), the detector list with on/off per built-in (production locks secret detectors), the class × context action matrix (only changed cells are sent), custom regex detectors, a scrubber sandbox (`pii_rules.test`) and the PII review queue (`pii_findings.list`); `/compliance/retention` edits days per data kind (shortening asks first; the answer's `existing_data` is shown); `/compliance/requests` and `/compliance/requests/$requestId` list, create (access/erase/object/restrict/rectify) and follow DSRs (store tasks with a progress bar, polled every 3 s until settled; cancel; access export download through `dsr.download`; the completion report link); `/compliance/encryption` lists the env data keys and sealed kinds with rotate, plus the vault status and re-wrap for `instance:admin`; `/compliance/kit` has the evidence pack download (org `compliance:admin`), the control catalog (new Op `compliance.controls`), the subprocessor list and privacy-notice snippet with copy, and re-applying erasures after a restore. `/:org/settings/audit` is the audit explorer (`audit.list` filters actor/kind/op/resource/time, changes per row, CSV/JSONL export of up to 100,000 entries per click), `audit.verify` per day, `audit.checkpoints` and the sinks (`audit_sinks.*`: create, enable, test, delete). Values the server withholds without `pii:read` (DSR subjects, consent record ids) render as "masked". Strings in `apps/web/src/messages/compliance.ts`.

**Agent**

| Route | Screen | Level | Tier |
|---|---|---|---|
| `/:org/:project/agent/runs`, `/:org/:project/agent/runs/$runId` | run history, transcript, tool calls, approvals, audit entries | P | v1 |

**Instance admin** (`/admin`, permission `instance:admin`)

| Route | Screen | Tier |
|---|---|---|
| `/admin` | nodes (roles, version, uptime, memory), cluster membership, schema versions | v1 |
| `/admin/health` | readiness per role, WAL depth, CH insert lag, backlog | v1 |
| `/admin/queues` | Oban queues: depth, latency, failures, retry/discard | v1 |
| `/admin/runtime` | workerd pool: processes (default 1, configurable, OD-74), restarts, cold loads, breaker states | v1 |
| `/admin/clickhouse` | tables, parts, disk, slow queries (`system.query_log`), merges | v1 |
| `/admin/storage` | object storage usage per org | v1 |
| `/admin/backups` | backup plans, runs, restore wizard and maintenance mode (13 §11, R-31) | v1 |
| `/admin/requests` | request traces of env-less requests and their settings (13 §19, R-31) | v1 |
| `/admin/settings` | signup policy, auth providers, SMTP, default retention, feature toggles (locked rows show "set by env var") | v1 |
| `/admin/alerts` | instance alert rules and incidents (ingest, jobs, disk, health, analytics backend) (12 §4, R-30) | v1 |
| `/admin/network` | trusted proxies and presets, range refresh status, client IP / geo header settings, the admin's own `whoami` result (12 §3.5, R-30) | v1 |
| `/admin/orgs` | org list, create, delete | v1 |
| `/admin/upgrades` | current/available version, pending migrations | v1 |

As built (Milestone B, #104): settings pages over today's Ops: `/:org/settings/general` (`orgs.get`/`orgs.update`, new), `/:org/settings/members` (`members.list`, new, read-only), `/:org/settings/webhooks[/$id]` (org-level endpoints, OD-84); `/settings/general` (`projects.get`/`projects.update`, new: name, IANA timezone), `/settings/environments` (`environments.list`, new; create) and `/settings/environments/$envId` (`environments.get`/`environments.update`, new: name, kind, retention; the OD-31 identity link; protection gates; identity secrets with rotate shown once and `require_verified_identity`), `/settings/ingest` (settings + ingest warnings), `/settings/crashes`, `/settings/automation` (script log sampling, script egress, connector model queries), `/settings/git` (clone URL, env branches, repo settings), `/settings/revenue` (currency and FX, sources with backfill, customer map), `/compliance/consent`, `/webhooks` (outgoing + incoming), `/webhooks/$id`, `/webhooks/incoming/$id` (incoming presets = the provider signature `scheme`), `/exports` and `/exports/$destinationId` (destinations, test, pause/resume, backfill, runs, ad-hoc SQL exports with download). Forms send only the changed fields (one audit row per save); secrets are write-only fields. Strings live in `apps/web/src/messages/en.settings.ts`.

As built (Milestone F, OXU-335 / OXU-339): every settings, compliance, account and instance-admin page is redesigned to `apps/web/DESIGN.md` on a shared kit (`components/settings/kit.tsx`: titled sections over one hairline panel, forms ≤ 640 with a save bar showing unsaved changes and Discard, `Facts`, `Ago`, `EnvKind`, `ConfirmDialog` with an optional typed confirmation), lists on `DataGrid`, detail entities in right-hand sheets (keys, members, audit entries, webhook deliveries, create forms) and full pages with breadcrumb and facts (webhook endpoints, export destinations, DSRs). Added: `members.update` (org role and the full set of project roles; only an owner gives, changes or removes the owner role; the org keeps one owner) and `members.remove` (membership and project roles; the account and its other orgs stay), both audited with old and new roles; KPI summaries on API keys (active, expiring within 30 days, unused 30 days), DSRs (open, past deadline, completed), webhook health, vault and job queues; "sign out all other sessions" on `/account/security`. Still open (OXU-335): invitations (no invite/SMTP backend), custom roles, `/security`, `/sso`, `/scim`, `/mcp`, `/shares`, editable `/admin/settings`, org create/delete, queue retry/discard and the other admin status Ops.

### 2.6 Data loading

- **No TanStack Start server functions, no BFF.** All requests go to the Elixir API on the same origin (cookie auth, §2.8).
- `@ket/api` exposes `api.op(name, input)` built on `openapi-fetch`, typed by OpenAPI `operationId` = Op name (`flags.update`). The Ops registry guarantees one `operationId` per Op.
  As built (Milestone B, #106): `packages/api-client` is generated by its own `scripts/generate.mjs` from `server/priv/openapi/ket.json` (types per `operationId` plus a route table with the `x-ket-*` facts; `--check` and the package tests fail when stale) over plain `fetch`, not `openapi-fetch`/`openapi-typescript`: no dependencies, and the same code builds requests, maps errors and parses SSE. It has bearer keys and the cookie session (`credentials`, `x-ket-csrf` on writes), request ids, `KetApiError` (the `Ket.Error` fields plus `requestId`), opt-in GET retries, `pages`/`items`/`all`, `batch`, `stream`/`sse` with `Last-Event-ID` reconnects, and `@ket/api/mock` (`createMockClient`, a fetch routing like the server). `@ket/api/query` holds dependency-free TanStack option builders (`opQuery`, `opInfiniteQuery`, `opMutation`) and the invalidation predicates; the `useOpQuery`/`useOpMutation` hooks come with the dashboard shell (#98).
- **Query keys** = `[opName, input]` (e.g., `["flags.list", {project_id, env_id}]`). Helpers `useOpQuery(name, input, opts)`, `useOpMutation(name)`, generated in `packages/api-client/src/react.ts`. This makes invalidation mechanical:
  - after a mutation succeeds, invalidate every query whose op shares the resource prefix (`flags.*`) and scope ids;
  - when the `env:<env_id>` channel pushes `{"kinds":["flags"],"ids":["flg_…"],"config_version":42}` (change made elsewhere: another member, agent, MCP, API), the same invalidation runs.
- Defaults: `staleTime` 30 s for definitions, 0 for live analytics, `gcTime` 5 min, `refetchOnWindowFocus` only for lists, retry 2 for GET on 5xx/network, never on 4xx.
- Route loaders: `loader: ({context, params}) => context.queryClient.ensureQueryData(opQuery("flags.get", …))` so navigation shows data without waterfalls; `pendingComponent` = skeleton after 150 ms (`pendingMs`), avoiding flashes.
- Analytics queries: `useInsightQuery` posts the query AST; `AbortController` cancels on unmount/param change; server kills the CH query on disconnect (01 §6.5). Long queries (> 2 s) show progress from channel `query:<query_id>` (rows read).
- Optimistic updates for toggles (flag enable, issue resolve) with rollback on error toast.
- Bootstrap: shell includes `<link rel="preload" href="/api/v1/me" as="fetch" crossorigin="use-credentials">` and `/api/v1/instance` (public: version, auth methods, enabled features, `source_url` for AGPL §13, §9.8). `GET /api/v1/me` returns member, memberships, effective permission sets per project/env, feature flags for the dashboard itself, and a `socket_token`.
- Permission-aware UI: buttons for Ops the member cannot run are hidden or disabled with a tooltip, from the permission set; the server still enforces (§11).
- As built (Milestone B, #98): until `@ket/api` (#106) is published, `apps/web/src/lib/api` is a hand-written stand-in with the same `api.op(name, input)` signature over a table generated from `server/priv/openapi/ket.json` (`pnpm --filter web gen:ops`), plus `opQuery`, `useOpQuery`, `useOpMutation` and `invalidateOp`; pages import only from `@/lib/api`, so the swap is one file. `/api/v1/me` and `/api/v1/instance` are served by `KetWeb.Session` (§2.8): `/me` = `{member, orgs: [{id, slug, name, role, permissions, projects: [{…, role, permissions, environments: [{id, slug, name, kind}]}]}], csrf_token, session: {id, expires_at, sudo_until}, features}`, permissions evaluated per project over every Op's permission with the built-in role matrix; `/instance` = `{version, auth_methods, setup_required, source_url}`. No `socket_token` yet (no `/socket`). Page tests use `src/test/api.ts` (mocked client) and `src/test/render.tsx` (`renderRoute(path, {api})` on the real route tree).
- As built (Milestone B, #99): `apps/web/src/lib/api` now sends every Op through `@ket/api`'s `createClient` (URL building, JSON query values, problem → `KetApiError`); the shell's `ApiError` is a `KetApiError` subclass and keeps the 401 / sudo handling, and `ops.gen.ts` remains only for the palette's Op summaries. `useInsightQuery` (`apps/web/src/lib/insights`) is the analytics hook; it polls handles because `/socket` (and `query:<query_id>`) does not exist yet.
- As built (Milestone B, #101): `apps/web/src/lib/api` `op()` now calls the generated `@ket/api` `Client` (cookie session, `x-ket-csrf` from `/me`), keeping its `ApiError`, 401 and re-auth handling; `KetWeb.OpsRouter` accepts the `ket_session` cookie when no bearer key is sent and requires `x-ket-csrf` on non-GET calls (`403 forbidden` otherwise). shortcut: no `reauth_required` sudo gate on Ops yet.

### 2.7 Realtime

As built (Milestone F, #106): `socket_tokens.create` is `POST /api/v1/environments/:env_id/socket_tokens` (`projects:read`, REST only, `secret_output`): a `Plug.Crypto` token (1 h, salted, signed with `KET_SECRET_KEY_BASE`) naming the key (`k`) or the member (`m`); `/api/v1/me` returns one naming the session (`s`). `Ket.Keys.verify_socket_token/1` reads it back for the socket, which must re-check the credential on connect; `/socket` itself is still to come.

One `Socket("/socket", {params: {token: socket_token}})` per tab; token = `Phoenix.Token` (member session id, 1 h, refreshed from `/api/v1/me`). API parity (R-3): the Op `socket_tokens.create` exchanges any API credential (`sk`, `pat`, `sat`) for the same 1 h socket token, so app servers and scripts' callers can join every channel below with the same filters and limits; channel authorization uses the credential's permissions exactly as for a member. Channels (server-side they subscribe to internal PubSub topics of 01 §7.2):

| Channel topic | Payload (server → client) | Purpose | Tier |
|---|---|---|---|
| `env:<env_id>` | `{"kinds":["flags"],"ids":[…],"config_version":n,"actor":"mem_…"}` | cache invalidation | v1 |
| `tail:<env_id>:<stream>` (`events`, `crashes`, `ai_requests`, `invocations`, `feedback`) | `{"rows":[…],"dropped":n,"sample_rate":0.25,"seq":k}` every 100 ms | live tail | v1 |
| `agent:<agr_id>` | step stream (owned by agent plan) | agent panel | v1 |
| `deploy:<env_id>` | deployment progress, health of new version | deploy dialog | v1 |
| `job:<job_id>` | progress/logs for exports, DSRs, script tests | progress UIs | v1 |
| `query:<query_id>` | `{"rows_read":n,"elapsed_ms":t}` | long query progress | v1 |
| `presence:<resource_id>` | Phoenix Presence diffs | "who is here/editing" | v1 |

Live tail design (P22 target, tightened in §10):
- Client joins `tail:<env>:events` with `{"filter":{"event":["checkout"],"props":[["$os","eq","iOS"]],"user":"usr_…"}}`; filters run **server-side** in the channel process before sampling.
- Server: channel process subscribes to `tail:<env_id>:events` PubSub (published by ingest after WAL append, already sampled to ≤ 5k rows/s per env per node by the ingest plan), applies filter, token bucket 1k rows/s per viewer, batches every 100 ms, truncates each row to ≤ 2 kB (properties beyond that elided with a marker).
- Limits: ≤ 20 tail subscribers per env per node **[est.]** (was 50 on the old 8 vCPU reference; the filter + JSON encode cost per subscriber is CPU-bound, so the cap scales with cores and is confirmed by `e2e/tail` on the 4 vCPU reference), ≤ 5 per member or API credential; excess → `{"error":"tail_limit"}`.
- Client: ring buffer 10k rows (oldest dropped), render via `requestAnimationFrame`-coalesced state updates into the virtualized grid; "pause" freezes rendering, keeps buffering.
- Reconnect: Phoenix auto-rejoin; gap shown as a divider "N rows missed".

### 2.8 Auth and session (SPA side; mechanism owned by `Ket.Accounts`, 01 §4.4)

- Cookie `ket_session` (`HttpOnly; Secure; SameSite=Lax`), same origin as the SPA. Mutations send `x-ket-csrf` (value returned by `/api/v1/me`, kept in memory only). As built (#98): `Secure` is omitted when `KET_PUBLIC_URL` starts with `http://` (browsers discard Secure cookies on plain-HTTP origins); a 401 counts as session loss only for `unauthenticated`, not for a wrong current password (`invalid_credentials`/`totp_required`).
- 401 from any call → clear query cache, redirect to `/login?next=<path>`. 403 → inline "no access" state, not a redirect.
- As built (Milestone F, #106): `sensitive: true` is a `use Ket.Op` option (shown as `x-ket-sensitive` and in `GET /api/v1/ops`), set on `keys.create`, `keys.rotate`, `secrets.reveal` and `ai_virtual_keys.create`; the other Ops the list below names do not exist yet and should set it when built. `GET /api/v1/me` also accepts a member token (`authorization: Bearer`), answering the same document with `credential: {key_id, kind}` in place of `csrf_token`/`session`.
- **Sudo mode [added]**: Ops tagged `sensitive: true` (secrets reveal, key creation, member role change, SSO config, script/Elixir hook deploy to production, delete project/env) return `403 reauth_required` unless the session re-authenticated in the last 10 min; the SPA opens a re-auth dialog (password, passkey, or SSO round-trip) and retries. Sudo applies to browser sessions only; an API credential calling a sensitive Op needs that Op's permission on the credential, and credentials themselves can only be created in sudo mode.
- Session list and revoke in `/account/security`.
- As built (Milestone F, #126): **2FA** is TOTP (RFC 6238, SHA-1, 6 digits, 30 s, ±1 step) in-house (`Ket.Accounts.TOTP`/`TwoFactor`): `POST /api/v1/me/2fa/setup` (sudo; `secret`, `otpauth://` `uri`, a sealed 15-min `enrollment`), `/enable` `{enrollment, code}` (answers 10 single-use recovery codes `xxxxx-xxxxx`, stored as SHA-256), `/disable` (sudo + a code or recovery code), `/recovery-codes` (sudo; replaces them). The key is a `Ket.Vault` envelope in `members.totp_secret` (AAD `ket-totp:<member id>`); `members.totp_last_step` makes each code single-use (an atomic `last_step < step` update), and second-factor failures share the login limiter (10 per IP and email). `POST /api/v1/session` takes `code` or `recovery_code`; `totp_required`/`invalid_totp` (401) otherwise. Orgs can require 2FA (`settings.security.require_2fa`, Ops `org_security.get|update`): a cookie session of a member without it gets `403 two_factor_required` on that org's Ops and live tail (SSO sessions pass; `member_sessions.auth_method` records `password|sso`). `/me` adds `two_factor` (`enabled`, `enabled_at`, `recovery_codes_left`, `required_by`), `session.auth_method` and `org_gates` (slug → `sso_required|two_factor_required`), which the org shell turns into a gate page. The QR code is drawn by a small in-repo encoder (`apps/web/src/lib/qr.ts`, byte mode, level M, versions 1–10). Passkeys, session lifetime and IP allowlist policies are not built.
- As built (Milestone B, #146): `KetWeb.OpsRouter` also takes the `ket_session` cookie when no `authorization` header is sent: the member acts in each Op's target org (`Ket.Ops` binds a key-less member actor without `org_id` to the target), every non-GET needs `x-ket-csrf`, and `keys.create`/`keys.rotate` answer `403 reauth_required` outside sudo mode (a fixed list until Ops carry `sensitive: true`). The `/api/v1/environments/:env_id/events/tail` stream still takes bearer keys only.
- As built (Milestone B, #98): `KetWeb.Session` serves `POST /api/v1/session` `{email, password}` (sign in, sets the cookie, answers `/me`), `DELETE /api/v1/session` (sign out), `POST /api/v1/session/reauth` `{password}` (sudo for 10 min), `GET|PATCH /api/v1/me` (`{name}`), `POST /api/v1/me/password` `{current_password, new_password}` (12..1024 chars; ends the other sessions), `GET /api/v1/me/sessions`, `DELETE /api/v1/me/sessions/:id`. The SPA retries a call answered `403 reauth_required` once after the re-auth dialog. Allowed `localStorage` keys add `ket:density`.
- As built (Milestone B, #104): `/api/v1` Ops accept the `ket_session` cookie when no `authorization` header is sent (`KetWeb.OpsRouter`): the member acts in the org of each call's target (from `org_id`, `project_id` or `env_id`; `Ket.Authz` still checks the member's roles there), and every non-GET call needs `x-ket-csrf` (`403` otherwise). The SPA's `api.op` now goes through the generated `@ket/api` `Client` (cookie, CSRF, request ids, query encoding), wrapped so callers keep `ApiError`; `@ket/api` resolves to `packages/api-client/src` by tsconfig paths, so the web build needs no package build step. Sudo (`403 reauth_required`) for sensitive Ops is not enforced on `/api/v1` yet.
- Multi-tab: `BroadcastChannel("ket")` propagates logout and env switch.
- No tokens in `localStorage`. Allowed `localStorage` keys: `ket:theme`, `ket:locale`, `ket:grid:*`, `ket:last-env`, `ket:panel:*`.
  As built (Milestone F): also `ket:theme:light`, `ket:theme:dark` (the light and dark theme triples) and their `:css` caches (the derived variables `theme.js` applies before first paint), `ket:density`, `ket:nav:*`.

### 2.9 Agent panel (UI only)

- Right-side sheet, available on every page; current route + selected entity ids are attached as context (`{route, env_id, resource: {type, id}}`).
- Renders the stream from `agent:<agr_id>`: text tokens, tool calls (`flags_update` with input JSON), tool results; mutation tool calls show a **diff** (before/after from the Op's `dry_run`).
- `confirmation_required` steps render an approval card (Approve / Reject / Edit input) that calls the confirm Op with `confirmation_id`; production-env confirmations use the destructive-red style.
- Script work: the agent's proposed script opens in the Monaco diff editor; "Run tests" and "Deploy" go through the same confirmation cards.
- Every completed step links to its `audit_entries` row.
- Viewers get a read-only agent (OD-73): only read tools are offered; mutation proposals render as copyable instructions, never as approval cards. Approval flow is the standard one (OD-67).

### 2.10 Serving from Phoenix, caching, CSP

- Build output `apps/web/dist/client` copied into `server/priv/static/app` at release build.
- `Plug.Static` for `/assets/*` with `brotli: true, gzip: true` (precompressed `.br`/`.gz` produced by the Vite build) and `cache-control: public, max-age=31536000, immutable`.
- Any `GET` with `accept: text/html` not matching an API prefix → `_shell.html` with `cache-control: no-cache` and ETag.
- Headers: `content-security-policy: default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; connect-src 'self' wss://<host>; worker-src 'self' blob:; font-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'` (embed routes `/s/*` override `frame-ancestors` per link, §2.14). `style-src 'self'` requires no runtime-injected `<style>` tags — **[verify]** Base UI / uPlot / Monaco do not inject styles; if any does, add a nonce-free hash or allow `'unsafe-inline'` for styles only (documented risk, styles only).
- Theme without flash and without inline scripts: `<script src="/assets/theme.js">` (≤ 400 bytes, render-blocking, reads `ket:theme` and sets `class="dark"` on `<html>`).

### 2.11 Theming, a11y, i18n

- **Theming**: coss CSS variables (`@coss/style`), our additions `--env-accent` (production red, staging amber, dev neutral), `--chart-1…10`. Modes: light, dark, system (`prefers-color-scheme` listener). Density: comfortable/compact (row height 36/28 px).
- **a11y**: target WCAG 2.2 AA. Base UI primitives handle focus/ARIA; our rules: every chart has a "View as table" toggle and a text summary (`aria-describedby`), keyboard crosshair (arrow keys step buckets), focus-visible rings, no color-only status (icons + text), `prefers-reduced-motion` disables animation, live tail is `aria-live="off"` with a "announce new errors" toggle. Gate: `@axe-core/playwright` on every route in e2e (zero serious/critical violations) + manual screen reader pass (NVDA + VoiceOver) each minor release.
- **Layout**: desktop only (OD-16). Min supported viewport 1280 × 720; no breakpoint-specific layouts, no touch-specific UI; the page scrolls horizontally below that width.
- As built (Milestone B, #98): strings live in `apps/web/src/messages/en.ts` behind a typed `t(key, vars)` (shortcut until a second locale: the keys become Paraglide message ids); `prefers-reduced-motion` shortens every animation and transition; the theme is applied before first paint by `/assets/theme.js` (371 bytes).
- As built (Milestone H, #615, R-52): motion is three springs, `spring-snappy` (270 ms), `spring-bouncy` (460 ms) and `spring-gentle` (450 ms), CSS `linear()` easings that `packages/ui/scripts/springs.mjs` generates from the damped-spring equation into `packages/ui/styles/tokens.css` (a test fails when the block is stale); no animation library. `components/ui/action-menu.tsx` holds the one model of an object's actions (`ActionList`: label, icon, shortcut from `lib/actions.ts`, `disabled` with a reason, one submenu level, destructive items last and only with a confirmation or Undo). `ContextMenu` draws it at the pointer (Base UI's context menu: right click, long press, the Menu key; Shift+F10 on macOS) and `ActionMenu` under a "…". `DataGrid` draws both for each row from `rowActions`, adding Open, Open in new tab, Copy link and Copy ID; a plain table's `ActionRow` draws them as the row's buttons and its context menu; `PageHeader overflow`, `ListRow`, `KpiCard`, dashboard tiles, chart points, tabs, sidebar links, `JsonInspector` and `CodeBlock` use the same model. Shift+right click, text fields and selected text keep the browser's menu. The rules are in `apps/web/DESIGN.md`; the pass over every page is #616.
- As built (Milestone H, #616, R-52): **errors** carry `cause` and `fix {text, command?, setting?, page?, docs?}` (01 §9.2), drawn by one component (`components/error-fix.tsx`) in error states, dialogs, toasts and the docs site's try-it; a Ket that does not answer is one lasting toast with the address that probes and refetches when Ket is back (`lib/reachability.ts`). **Dangerous actions** go through one `components/ui/confirm-dialog.tsx`; `gen-ops.mjs` lists the registry's risky Ops as `RISKY`, and `src/test/destructive.test.ts` fails on a page that runs one without asking (or without a written reason, such as a real Undo). **Layout shift**: `e2e/shift.spec.ts` (`pnpm --filter web shift`) loads every route of the screenshot manifest at 390 and 1440 with answers and fonts held back and limits what the Layout Instability API reports to 0.025 on a first (0.09 at 390; a few named routes more) and 0.01 on a second visit; `lib/held-heights.ts`, installed on `<main>` and the agent panel, gives each `aria-busy` skeleton the height its content had last time (localStorage, keyed by a hash of the page and width, forgotten on sign-out; none when nothing came), and on a first visit the sections below a skeleton of unknown height wait for it, at most 1.2 s (`shows-in-order`). Rules in `apps/web/DESIGN.md`.
- **i18n**: Paraglide JS 2 messages in `apps/web/messages/<locale>.json`; Biome lint rule (custom GritQL plugin **[verify Biome plugin support]**, fallback eslint-plugin-i18next-style check in CI) forbids raw string literals in JSX. Numbers, dates, durations, currency (micro-USD → `Intl.NumberFormat`) via `Intl` with the member's locale; timezone = project timezone toggle vs local. Data keys (event names, properties) are never translated. RTL: later (logical CSS properties used from day one: `ms-*`/`me-*` in Tailwind).

### 2.12 Dashboard performance budgets (tightens 01 P21/P22)

| # | Metric | Budget | How measured / gate |
|---|---|---|---|
| UP1 | Shell JS (router, query, ui base, api client, socket) | ≤ 160 kB gz | `scripts/check-bundle-budgets.ts` reads Vite `manifest.json`, sums gz of static import graph per entry; PR fails over budget |
| UP2 | Any route chunk (static imports beyond shell) | ≤ 70 kB gz; insight routes ≤ 95 kB gz (incl. uPlot) | same script |
| UP3 | Lazy heavy chunks | ECharts modular ≤ 180 kB gz; markdown ≤ 40 kB gz | same script (separate budget table) |
| UP3-editor | Editor chunk only (Monaco core + `ts.worker` + `editor.worker`, loaded on the editor routes only, §2.4) | ≤ 2.3 MB gz (measured 2.2 MB gz, 1.63 MB br, S-UI2; raised for this chunk only on the owner's ruling, 2026-11-21). The shell and every other route keep UP1, UP2 and UP4 unchanged | same script (separate budget table) |
| UP4 | Initial JS total on any first load | ≤ 250 kB gz (01 P21) | Lighthouse CI `total-byte-weight` assertion on 10 key routes |
| UP5 | LCP cold (Lighthouse desktop preset, throttled to Fast 4G) | ≤ 2.5 s; cached ≤ 1.2 s | Lighthouse CI (`@lhci/cli`) against compose with fixture data, nightly + PR on `apps/web/**` |
| UP6 | TTI / TBT cold, desktop preset with 4× CPU throttle (stands in for a weak laptop) | TTI ≤ 3.0 s, TBT ≤ 200 ms | Lighthouse CI |
| UP7 | Route change, data cached | p75 ≤ 100 ms to paint | Playwright + `performance.mark` around router `onResolved`; 20 navigations sampled |
| UP8 | Route change, data not cached | skeleton ≤ 150 ms; content = API p99 + ≤ 50 ms render | Playwright trace |
| UP9 | Time-series render (10 series × 2k pts) | ≤ 16 ms; 100k raw ≤ 50 ms; zoom p95 frame ≤ 16.7 ms | `apps/web/bench/charts.spec.ts` (S-UI1 harness kept as regression bench, > 10 % median regression fails) |
| UP10 | Server downsample overhead | `lttb` adds ≤ 250 ms p99 on 1M source points **[est.]** (was 150 ms on 8 vCPU; CH reads the source in parallel, so this scales roughly with cores when CH is co-located) | `server/bench/query_lttb.exs` against CH fixture |
| UP11 | DataGrid 100k rows | scroll p95 frame ≤ 16.7 ms; ≤ 60 DOM rows mounted; JS heap ≤ 150 MB | `apps/web/bench/grid.spec.ts` (CDP `Performance.getMetrics`) |
| UP12 | Live tail at 1k rows/s | main-thread busy ≤ 15 %; no long task > 50 ms | `apps/web/bench/tail.spec.ts` with synthetic channel feed |
| UP13 | Monaco open | cold ≤ 1.5 s (chunk + types), warm ≤ 200 ms; diagnostics ≤ 500 ms after keystroke on 2k-line script | `apps/web/bench/editor.spec.ts` |
| UP14 | Long session memory | ≤ 300 MB JS heap after 1 h with tail + 3 dashboards open | weekly soak (Playwright, heap snapshots at 0/30/60 min) |
| UP15 | Bootstrap API (`/me`, `/instance`) | p99 ≤ 15 ms server (single-request latency from ETS, not core-bound; unchanged on 4 vCPU) | k6 `api_bootstrap` |
| UP16 | Warm view (R-33): every above-the-fold tile painted after navigation | p95 ≤ 1.0 s (batched `dashboards.run`, warm cache) | Playwright on the overview view with fixture data (15 §5.8) |
| UP17 | Server export render (R-33) | one insight PNG ≤ 1.5 s, one-page PDF ≤ 2 s, a 20-tile dashboard PDF ≤ 15 s on the reference runner **[est.]** | `server/bench/render.exs` (harness only) |

As built (Milestone B, #98), harnesses only (never run by agents): `pnpm --filter web build && pnpm --filter web bench:budgets` (UP1/UP2/UP3 from `.vite/manifest.json`, exits 1 over budget) and `pnpm --filter web bench:route` (UP7 p75 route change and a cold TBT/LCP probe on the real shell, `/api/v1` answered in the browser by `e2e/api-fixture.ts`).

Benchmark runner: dedicated machine matching the reference hardware (4 vCPU / 8 GB / NVMe, OD-39; 01 §11.3), Chrome stable pinned, results stored as JSON artifacts on `main` for baseline comparison. Browser-side budgets (UP1–UP9, UP11–UP14) measure the client and are not affected by the server re-base.

### 2.13 Spikes for this section

| Id | Question | Pass | Fallback |
|---|---|---|---|
| S-UI1 | Chart lib per chart class | table §2.2 | ECharts everywhere |
| S-UI2 | TanStack Start SPA build served by Phoenix (shell fallback, hashed assets, precompressed, CSP with Monaco workers) | all routes deep-linkable, CSP clean, no inline script | plain Vite + TanStack Router SPA (same code, drop Start) |
| S-UI3 | coss ui + Base UI under strict CSP and React 19 | no CSP violations, axe clean on component gallery | allow `style-src 'unsafe-inline'` |

Answered
- Desktop only, no responsive layouts (OD-16); §2.11.
- End-user PII for members without `pii:read` is **masked** (e.g. `a•••@acme.com`), not hidden (OD-26); unmasking is an Op that needs `pii:read` and is audited.
- Public links and iframe embeds are v1 (OD-15); §2.14.

Risks
- Monaco is large (2.2 MB gz measured, UP3-editor ≤ 2.3 MB gz); the editor is slow to open on weak machines. Mitigation: it loads only on the editor routes, prefetch on hover of the Scripts link at most; if UP3-editor or UP13 is exceeded, fallback CodeMirror 6 + `@valtown/codemirror-ts`-style TS integration **[verify exists]**.
- TanStack Start SPA mode is newer than plain Vite SPAs; S-UI2 gives a no-rewrite fallback (Router without Start).
- Op-name query keys depend on stable Op names; renaming an Op is a breaking change for the UI cache logic (but also for MCP), so renames go through deprecation like any API change.

### 2.14 Public links and embeds (v1, OD-15) [added]

Share a dashboard or a single insight read-only with people who have no Ket account, or iframe it into the customer's own admin panel. Viewers are untrusted (they are not members), so this path keeps full end-user protections.

```sql
CREATE TABLE share_links (
  id               uuid PRIMARY KEY,               -- shl_
  env_id           uuid NOT NULL REFERENCES environments(id),
  target_type      text NOT NULL CHECK (target_type IN ('dashboard','insight')),
  target_id        uuid NOT NULL,
  mode             text NOT NULL CHECK (mode IN ('link','embed')),
  token_hash       bytea NOT NULL UNIQUE,          -- sha256(token); token = ket_shr_<base62 32 bytes>, shown once
  embed_secret_enc bytea,                          -- embed only: HMAC key for signed URLs (Ket.Vault envelope)
  allowed_origins  jsonb NOT NULL DEFAULT '[]',    -- embed only: frame-ancestors list, exact origins
  locked_filters   jsonb NOT NULL DEFAULT '{}',    -- filters always applied server-side
  expires_at       timestamp(6) NOT NULL,          -- default now + 30 d, max 365 d
  revoked_at       timestamp(6),
  created_by       text NOT NULL,                  -- mem_… / sat_…
  last_viewed_at   timestamp(6),                   -- updated at most once per minute
  inserted_at      timestamp(6) NOT NULL
);
```

- Ops: `shares.create`, `shares.list`, `shares.revoke` (audited, permission `dashboards:share`); `shares.view` is the only public Op and takes the token as its credential.
- URLs: `/s/<token>` renders a stripped read-only shell (no nav, no agent, no command palette). Mode `link` is served with `frame-ancestors 'none'`; mode `embed` with `frame-ancestors <allowed_origins>`. Signed embeds: the customer's backend appends `exp=<unix>&filters=<base64url json>&sig=<base64url HMAC-SHA256(embed_secret, "<token>.<exp>.<filters>")>`; `exp` ≤ now + 24 h; `filters` merge into `locked_filters` (e.g. one tenant of the customer's app sees only its own group). Unsigned embed URLs are refused when the link has `embed_secret_enc`.
- What a viewer can do: run the target's **stored** query definitions only (the viewer never submits a query AST), change the date range within the target's max range, refresh. Results go through the cached-insight path (01 P17). PII is masked as for a member without `pii:read` (OD-26); user lists, profiles, raw event explorers and SQL cannot be shared (target types are only `dashboard` and `insight`).
- Exports (R-33, 15 §6.9): `allow_export` (default off) and `export_formats` let a viewer download the target through the public `shares.export`, masked, 10 per minute per token.
- Limits: 60 req/min per token, 120 req/min per IP, ≤ 4 concurrent CH queries per token; over → `429 rate_limited`.
- Unknown, expired and revoked tokens all return `404 not_found` (no oracle). Revoke takes effect on every node through config propagation (01 P8, p99 ≤ 1 s).

As built (Milestone F, OXU-238): `Ket.Insights.Shares` (`share_links`, `shl_`) adds `org_id`/`project_id` (denormalized for the org list), `token_hint` (last 4 characters), `label` and `max_range_days` (1..365, default 90: the viewer's range cap; the presets are 1h, 24h, 7d, 30d, 90d); `locked_filters` is a list of AST filters (default `[]`; an object `{prop: value}` is shorthand for event `eq` filters, also inside a signed `filters` param). Permission `dashboards:share` is a new special (owner, admin, project_admin). Ops: `shares.create` (env-scoped, `confirm: always`, token and embed key returned once, plus `url`), `shares.list` (org-scoped, narrowed by project/env/target, `include_revoked`), `shares.revoke` (env-scoped, immediate: every view reads the token row), `shares.view` (`POST /api/v1/shares/view`, no credential but the body's `token`; `KetWeb.OpsRouter` authenticates a `:share` actor holding only `insights:read` in the share's environment, refuses it in batches, answers `cache-control: no-store`). Without `tile_id` the view returns the layout (names, sizes, text tiles, chart options; never query definitions) and the allowed ranges; with `tile_id` it runs that tile's stored AST insight under the range, the dashboard's interval and filters, the locked filters and the signed filters (stat tiles of trends get the previous period). SQL insights cannot be shared and SQL/view tiles stay blank in shared dashboards (raw rows cannot be masked, OD-26). A missing token is `401`; unknown, expired, revoked, a deleted target and a bad signature are all `404`. Not built: the per-link `frame-ancestors` header waits for the Elixir SPA plug (`KetWeb.Endpoint`); `Shares.frame_ancestors/1` returns the directive it will send. Dashboard: a Share dialog on `/dashboards/$dashboardId` and saved insights, the public page `/s/$token` (also the embed; `?theme=light|dark`, signed params passed through) and `/:org/settings/shares`. Review fixes (Milestone F): the limits are 10 req/s per token and 5 req/s per IP (burst 200 each: a page load is one call plus one per tile, and an embed has many viewers), the IP bucket is charged before the token lookup (unknown tokens count) and the route's body is capped at 16 KiB; the page runs at most 3 tiles at once and waits `retry-after` on a 429. An embed needs 1..20 origins, and `locked_filters` (and signed filters) are validated like planner filters when given. A `:share` actor is refused by every Op but `shares.view` (`Ket.Ops`). Until the `frame-ancestors` header lands, the dialog does not promise framing control.

---

## 3. Public API surface

### 3.1 REST + OpenAPI; GraphQL decision

- **App API parity (R-3)**: every capability the dashboard or scripts use is an Op in the one registry (01 D13, ADR-31) and is callable on `/api/v1` with API credentials; there are no dashboard-only or script-only features. Environment/project-scoped Ops accept the env's secret key (`sk`); org- and instance-scoped Ops (members, SSO, org webhooks, `admin.*`) need a credential at that scope (`sat` or `pat`), because an env key cannot hold them. The dashboard is just another API client (§2.6); realtime channels are reachable with API credentials through `socket_tokens.create` (§2.7); share-link reads are the public `shares.view` Op (§2.14). CI test `Ket.Ops.ParityTest` fails if any route the SPA calls, or any bridge op the scripts runtime exposes, has no Op with an `operationId`.
- Every action is an Op (01 §9.3); `KetWeb.OpsRouter` is generated from the registry; `open_api_spex` schemas on each Op produce `/api/v1/openapi.json` (built at compile time, served as a cached binary with ETag; ≤ 5 ms).
  As built (Milestone B, #106): `KetWeb.OpsRouter` matches each Op's `http` route from the compile-time registry (a literal segment wins over a param), takes path params plus the query (GET/DELETE; array and object fields as JSON text or comma-separated) or the JSON body (≤ 8 MiB), and runs `Ket.Ops.run/4`; the parity test (`server/test/ket_web/ops_router_test.exs`) routes every Op through the public listener. `/api/v1/openapi.json` serves the committed document from `persistent_term` with a strong ETag. Auth today is `Authorization: Bearer` keys on the `rest` surface; the `ket_session` cookie with the `x-ket-csrf` check joins with `Ket.Accounts` (#98). Problem bodies carry `request_id`.
- `operationId` = Op name; `tags` = context; `x-ket-permission`, `x-ket-confirm`, `x-ket-dry-run`, `x-ket-scope` vendor extensions carry Op metadata so docs, `@ket/api`, MCP and the agent see the same facts.
  Added (Milestone B, #106): also `x-ket-risk`, `x-ket-idempotent`, `x-ket-long-running`, `x-ket-sunset` and `x-ket-page` (`{items, cursor}` on list Ops); false flags are left out.
  Added (Milestone F, #106): `x-ket-sensitive`, `x-ket-secret-output`, `x-ket-approval`, `x-ket-errors` (the `Ket.Error` codes an Op can answer: the common ones plus those its metadata implies, `KetWeb.ApiSpec.errors/1`) and `x-ket-examples` (each example's `{input, note}`); the `200` response carries the example outputs as `examples`, `Problem` documents `request_id`, a `cookie` security scheme (`ket_session`) sits next to `bearer`, and the session and bootstrap routes (`api.instance`, `api.me`, `api.session.*`, `api.me.*`) plus `GET /api/v1/ops` (`api.ops`) are in the document. `Ket.Ops.DocCoverageTest` checks every Op's summary, description, examples and error codes; `Ket.Ops.ParityTest` checks every Op route, every bridge op (an Op, a named Op twin, or the plumbing allowlist `net.fetch`, `secrets.get`, `log.flush`, `scratchpad.load`) and every Op name and non-Op route the SPA source calls. The parity gap it found, `user.kv.incr`, now has the Op `users.kv_incr`. `@ket/api` route entries add `idempotent`, `longRunning`, `sensitive`, `secretOutput`, `approval`, `sunset` and `errors`; the client adds `me()`, `instance()`, `catalog()` and `onReauthRequired` (retry once after sudo re-auth).
- Each Op MUST have: summary, description, at least one request and response example, documented error codes. CI test `Ket.Ops.DocCoverageTest` fails otherwise.
- OpenAPI version: whatever `open_api_spex` emits (3.0.x; 3.1 support **[verify]**). `openapi-typescript` and our markdown generator (§4.3) accept both.
- Non-Op HTTP surfaces documented as separate OpenAPI documents (hand-maintained schemas, contract-tested): ingest `/i/v1`, flags `/f/v1`, computed `/c/v1`, AI proxy `/ai/v1` (OpenAI/Anthropic-shaped), SCIM `/scim/v2`.
- **GraphQL: not planned.** Reasons: (1) the Ops registry already yields REST, MCP and agent tools from one definition; GraphQL would be a fourth surface with its own authz and cost model; (2) the heavy read use case (analytics) is already a query AST endpoint, and graph traversal over app entities is shallow (org → project → env → resources); (3) Absinthe adds dataloader/N+1 and query-cost work on a SQLite-capable app DB with ≤ 50 ms transaction rules. Revisit if customers ask; a GraphQL layer could be generated from the registry later.
- Bulk ops: `POST /api/v1/batch` with ≤ 50 Op calls `{ops:[{name, input}]}`, each authorized and audited independently, non-atomic, results in order **[added]** (used by CLI imports and the agent).
  As built (Milestone B, #106): results are `{ok: true, output} | {ok: false, error: <problem>}`; each call takes one rate-limit token; `events.tail` is refused per item (it streams).

### 3.2 Versioning and deprecation

- API major in the URL. Within `v1`: additive only (new endpoints, optional fields, new enum values documented as "open enums"). `oasdiff breaking` gate in CI (01 §3.4).
- Deprecation: response headers `Deprecation: @<unix-ts>` ([RFC 9745](https://www.rfc-editor.org/rfc/rfc9745) **[verify]**) and `Sunset: <HTTP-date>` ([RFC 8594](https://www.rfc-editor.org/rfc/rfc8594)), `Link: </docs/reference/api/changelog.md>; rel="deprecation"` (relative to the instance, which serves the bundled markdown, §4.5). To show who is affected: each call to a deprecated Op increments `ket_api_deprecated_calls_total{op}` and sets `api_keys.last_deprecated_call_at` / `last_deprecated_op` on the calling credential (write coalesced to once per minute per credential), shown on `/settings/keys` and `/account/tokens`.
  As built (Milestone B, #106): an Op declares `deprecated: %{since: date, sunset: date | nil}` in `use Ket.Op`; the router sends the three headers and counts `ket_api_deprecated_calls_total{op}`, the document marks it `deprecated` with `x-ket-sunset`. The per-credential `last_deprecated_call_at` / `last_deprecated_op` columns wait for the keys UI (#146).
  As built (Milestone F, #106): the columns exist; a REST or batch call of a deprecated Op over a key notes it in ETS (`Ket.Keys.note_deprecated/2`, newest call wins) and the 60 s key flush writes it, so each key gets at most one write per minute. `keys.list`/`keys.get` return both fields and `/settings/api-keys` shows a "Calls deprecated <op>" badge. Session callers have no key and are only counted in the metric.
- A new major (`v2`) runs alongside the old for ≥ 12 months; SDKs pin a major.
- Server SemVer major ≠ API major; a server release MAY ship both `/api/v1` and `/api/v2`.
- Ingest `/i/v1` and the packed format have their own version byte (ingest plan); the AI proxy follows upstream provider shapes.
- Script API: versioned by `@ket/script-types` SemVer plus a per-script `compatibilityDate` (scripting plan owns semantics; the script API reference lists the members added or changed per date).

### 3.3 Outbound webhooks (public contract)

`Ket.Pipelines` owns delivery (queue, retries, destinations). This section fixes the public wire contract.

- Scope: this signing scheme (D18 in 01) is used for **every** Ket-originated signed request: management webhooks, crash/insight alert webhooks (06 §2.10), pipeline destinations, the messaging webhook channel, and `utils.webhook({sign})` from scripts (03 §7). Every server SDK ships one verifier (`ket.webhooks.verify(headers, body, secret)`), and the script helper `utils.verifyHmac({scheme: "standard-webhooks"})` verifies the same scheme for incoming webhooks.
- Endpoint scope (OD-84): **environment** endpoints (`webhooks.create {env_id, …}`) receive resource events of that env; **org** endpoints (`webhooks.create {org_id, …}`, managed in `/:org/settings/webhooks`) receive org events. Both are v1, same delivery pipeline and contract.
- Endpoint registration: Op `webhooks.create {env_id | org_id, url, events:[…], description, secret?}`; secret format `whsec_<base64 32 bytes>` (Standard Webhooks format, deviating from `ket_<kind>_` so off-the-shelf verifiers work); shown once.
- Request: `POST <url>`, `content-type: application/json`, headers:
  - `webhook-id: wdl_<26>` (same across retries → receiver dedupe)
  - `webhook-timestamp: <unix seconds>`
  - `webhook-signature: v1,<base64(HMAC-SHA256(secret, "<id>.<timestamp>.<body>"))>` (space-separated list during rotation, both old and new for 24 h)
  - `user-agent: Ket-Webhooks/1` (no docs domain, OD-75)
- Body envelope:
  ```json
  {
    "id": "wdl_01jdc…",
    "type": "issue.created",
    "api_version": "v1",
    "created_at": "2026-11-20T10:00:00.000Z",
    "org_id": "org_…", "project_id": "prj_…", "env_id": "env_…",
    "actor": {"kind": "member", "id": "mem_…"},
    "data": { "object": { …same schema as GET of that resource… }, "changes": {"status": ["unresolved","resolved"]} }
  }
  ```
  On org events `project_id` and `env_id` are `null`.
- Event types (v1). Environment: `flag.created|updated|deleted`, `script.deployed|rolled_back`, `deployment.failed`, `git.ref_updated`, `deploy_request.created|approved|rejected`, `policy.halted`, `report.delivered`, `issue.created|regressed|resolved`, `feedback.created`, `alert.triggered`, `dsr.completed`, `export.completed`, `key.created|revoked`, `ai.budget_exceeded`, `share.created|revoked`. Org: `member.added|removed|role_changed`, `project.created|deleted`, `environment.created|deleted`, `sso.connection_changed`. Catalog generated from `Ket.Pipelines.EventTypes` into `docs/reference/webhook-events.md`.
- Delivery: success = 2xx within 10 s. Retries at +5 s, +5 m, +30 m, +2 h, +5 h, +10 h, +10 h (≈ 27 h total); then the delivery is `failed`. Endpoint auto-disabled after 5 consecutive days of failures, with email to project admins (org admins for org endpoints). Manual replay of any delivery from the UI/API for 30 days.
- **[added] Operations**: `webhooks.redeliver` (a stored delivery again: back to pending, attempts reset, same body and `webhook-id`, new timestamp and signature), `webhooks.get` includes `health` (last 24 h counts per status, success rate, last success/failure, `failing_since`), `webhooks.event_types` (the catalog with descriptions and an example object per type), `webhooks.preview` (the exact request a delivery of a type would make, without sending; only the type's example is signed with the endpoint's secret, a caller-given `object` and any agent or MCP preview are signed with a returned throwaway secret, so preview is no signing oracle; as built it also needs `pipelines:write`, is audited and is always an approval for agents and MCP). An hourly `Ket.Webhooks.Maintenance` job re-queues deliveries left `pending` for 14 h by a node that died mid-attempt and that have no queued Deliver job (or fails them when the lost attempt was the last) and prunes delivery logs after 30 days, in batches until the backlog is gone (5 min budget per run). Redelivering a still-retrying delivery cancels its old job. Agents and MCP may create endpoints: they never pass a secret and never see the generated one.
- **As built (Milestone F, #107)**: org events go through `Ket.Webhooks.enqueue_org/5` (in the change's transaction) to org-level endpoints only; an environment endpoint cannot list them in `events` (`invalid_input`), and `webhooks.event_types` returns each type's `scope` (`environment`/`org`) with `subscribable` for the given endpoint scope. Org events may carry `data.changes` (`member.role_changed`: `{role: [old, new]}`). Today `environments.create` emits `environment.created`; `member.*`, `project.*`, `environment.deleted` and `sso.connection_changed` are in the catalog and are emitted by the Ops that add those changes (none exist yet). Secret rotation is the Op `webhooks.rotate_secret {org_id, env_id?, id, secret?}` (new secret returned once, never to agents/MCP; endpoints show `previous_secret_valid_until`). The catalog lives in `Ket.Webhooks` (not `Ket.Pipelines.EventTypes`); `mix ket.gen.webhooks` writes `docs/reference/webhook-events.md` and `Ket.Webhooks.SigningTest` fails when it is stale. Signing is tested against the Standard Webhooks reference vector and a StreamData property with Ket's own receiver verifier.
- Ordering: not guaranteed; receivers use `created_at` + resource `updated_at`.
- Egress through `Ket.Egress` (SSRF guard, 01 §13).
- Distinct from **event destinations** (streaming analytics events to Segment/S3/HTTP), which `Ket.Pipelines` designs; they share signing. Event destinations are 23 Part C (R-42).

### 3.4 Rate limits, errors, request ids (surface rules)

- API: per actor 600 req/min burst 100 (default, instance-configurable; protects the server from runaway clients and scripts, not a quota); `ratelimit-*` headers (01 §9.4); `429 rate_limited` with `retry-after`.
  As built (Milestone B, #106): an ETS token bucket per credential (`Ket.Ingest.RateLimit.check_api/3`, 10/s refill, burst 100, split across `api` nodes), set by `config :ket, KetWeb.OpsRouter, rate: {per_second, burst}`; `ratelimit-limit` is the burst, `ratelimit-reset` the seconds until the bucket is full.
- Errors: RFC 9457 problem+json, `type: "urn:ket:error:<code>"` (stable, no domain needed, OD-75), plus `code` and `request_id` (the `req_` id also sent as `ket-request-id`, 13 §12); each code has an anchor in `docs/reference/errors.md#<code>`, generated from the `Ket.Error` code registry (§4.3).

### 3.5 API performance budgets

| # | Path | Budget | Bench |
|---|---|---|---|
| AP1 | `/api/v1` CRUD | 01 P18 re-based: p99 50 ms at ~1k req/s **[est.]** (was 2k req/s on 8 vCPU; Phoenix + JSON encode + app DB tx are CPU-bound, so throughput halves, latency at that load holds) | `k6/api_crud` |
| AP2 | `GET /api/v1/openapi.json` | p99 5 ms, served from `persistent_term` binary | `k6/api_openapi` |
| AP3 | `POST /api/v1/batch` (50 small reads) | p99 150 ms (one request, ops run in sequence on one core; unchanged on 4 vCPU) | `k6/api_batch` |
| AP4 | Webhook enqueue → first attempt | p99 2 s | `e2e/webhook_latency` (mock receiver) |
| AP5 | Webhook throughput | ~1k deliveries/s per jobs node **[est.]** (was 2k on 8 vCPU; outbound TLS handshakes and JSON encode are CPU-bound), signing ≤ 20 µs (single-core, unchanged) | `bench/webhook_sign.exs`, `k6/webhook_fanout` with mock receivers |

Answered
- Webhooks are per environment **and** per org, both v1 (OD-84); org types listed above.
- No docs domain (OD-75, R-4): error `type` is a URN, the webhook user-agent carries no URL, deprecation links are instance-relative.

Risks
- `open_api_spex` emitting 3.0 only would limit JSON Schema features (e.g., `const`, `prefixItems`). Mitigation: stay inside the 3.0 subset; post-process to 3.1 if needed.
- Additive-only rules break on "open enums" if SDKs generate closed enums. Mitigation: generator config forces unknown-enum tolerance; contract tests feed unknown values.

---

## 4. Docs (markdown in the repo, R-4)

### 4.1 Decision

Docs are plain markdown files in the repo under `docs/`, the source of truth for prose. **R-50 (2026-12-11) reverses "no docs site"**: the docs site `apps/docs` renders the same files (plan 30 is binding for it: pipeline, tabs, design, mock and try-it, search, MCP, versions, targets, `[docs]` in `bill.toml`); third-party generators (Fumadocs, Starlight, Docusaurus, Mintlify) stay out. Ket has no docs domain of its own (OD-75). Readers are: people browsing the repo (GitHub renders markdown), the docs site, the dashboard help sheet (§4.5), coding agents via `llms.txt`, and the docs MCP of an instance or the site (OD-71). Generated references are markdown files committed next to the hand-written ones, plus the data files of 30 §5.2.

Why markdown stays the source: it renders everywhere, diffs cleanly in PRs and is what agents read best; the site adds what markdown cannot (search, try-it, versions) without a second copy of any text.

The tree below is the original layout; the site's tab folders and the moves of today's pages are in 30 §6.

### 4.2 Layout

```
docs/
├─ README.md                  index: one line per folder/file; source for llms.txt
├─ get-started/
│  ├─ ket-as-non-collector.md keep Plausible/Umami/Matomo/PostHog/Sentry as the collector, Ket uses their data (12 §9)
│  ├─ what-is-ket.md          concepts in one page: org → project → environment (OD-87), client, events, flags, scripts, AI proxy
│  ├─ self-host-quickstart.md docker compose in 5 min
│  └─ sdk/                    js.md, react.md, node.md, workers.md, python.md, go.md, kotlin-android.md, swift-ios.md
│                             (Android is the first native SDK, iOS after; Sentry-SDK compatibility for mobile crashes, OD-11)
├─ concepts/
│  ├─ tenancy-keys-rbac.md    org/project/env/client; keys pk/sk/vk/pat/sat; roles; trusted admins vs untrusted end users (R-1)
│  ├─ events-identity.md      events & properties, identity (anonymous → identified, SDK reset() required, OD-41), users, sessions, devices; env user links (OD-31)
│  ├─ packed-format.md        KPK overview + why
│  ├─ insights.md             insights, cohorts, dashboards, SQL with HogQL-style sugar (OD-42), public links/embeds
│  ├─ crashes.md              crashes, issues, releases, symbolication
│  ├─ feedback.md             feedback & satisfaction estimates
│  ├─ flags.md                flags, variants, rollouts, KEX expression rules (OD-45), local evaluation, experiments
│  ├─ ai-proxy.md             providers, model aliases, decision model, routing, caching, conversations, budgets, log levels (OD-55)
│  ├─ scripts.md              hooks: sync by default, `.background` variants (R-5); classes & deadlines; bridge; effects; esm.sh imports (OD-76); versions/deployments/rollback; durable jobs; cron; Elixir hook modules (OD-08)
│  ├─ data-stores.md          User Store (OD-18), computed values, config vars, secrets, connectors
│  ├─ messaging.md            messaging & journeys
│  ├─ compliance.md           consent, DSR, retention, PII
│  └─ ai-native.md            MCP server, dashboard agent, permissions & audit
├─ guides/
│  ├─ reverse-proxy.md        TLS and the single public hostname: path routing for /i, /f, /c, /ai (OD-86); nginx, Caddy, Traefik, Cloudflare, CloudFront, Fastly, Vercel: trusted proxies, client IP and geo headers (12 §3.6)
│  ├─ alerts.md               ops alert rules, metrics catalog, routing, quiet hours, incidents (12 §4)
│  ├─ opentelemetry.md        sending OTLP to Ket, limits, user linking, exporting to Grafana Cloud/Tempo/Jaeger (12 §6)
│  ├─ integrations/           one page per integration kind (12 §13)
│  ├─ source-maps.md          CLI, Vite/webpack/esbuild plugins
│  ├─ server-side-flags.md    local evaluation
│  ├─ ai-sdk-base-url.md      putting Ket in front of OpenAI/Anthropic/Gemini/OpenRouter SDKs
│  ├─ scripts-workflow.md     writing, testing, deploying scripts (dashboard, CLI, CI with sat tokens)
│  ├─ app-api.md              using the secret-key REST API for everything the dashboard does (R-3)
│  ├─ connectors.md           connecting app databases safely (read-only users, scoping, private networks, OD-29)
│  ├─ mcp-clients.md          using the MCP server from Claude/Cursor/etc.
│  ├─ migrate-*.md            from PostHog / Mixpanel / Amplitude / Sentry / LaunchDarkly
│  └─ gdpr-ccpa.md            setup checklist
├─ recipes/<slug>/            README.md + script.ts + test.ts + fixtures.json (§4.4)
│  ├─ smarter-model-for-new-users      owner example 1: users created within the last day (`>`, OD-02) get the smarter model
│  ├─ discount-after-10-triggers       owner example 2: free users, cap with `Math.min` (OD-03), per-user data under `ctx.user` (OD-04)
│  ├─ discord-alert-server-crash       owner example 3: priority 5 = most urgent (OD-06)
│  ├─ downgrade-long-conversations     owner example 4: sync `ai.conversation.newMessage` (OD-05)
│  └─ [added] rollout-by-cohort, kill-switch-on-error-spike, churn-risk-computed-value, weekly-digest-job, slack-alert-on-regression
├─ reference/                 GENERATED, committed, never edited by hand (§4.3)
├─ self-hosting/
│  ├─ requirements-sizing.md  reference box 4 vCPU / 8 GB / NVMe (OD-39), table by events/day (§5.1)
│  ├─ compose.md · helm.md    Docker only (OD-85); image ghcr.io/<org>/ket (OD-83)
│  ├─ configuration.md        app DB (SQLite/Turso vs Postgres/AlloyDB); ClickHouse ≥ 25.8 LTS (OD-32), ClickHouse Cloud best-effort (OD-33); object storage (FS, S3, Garage); Valkey optional (OD-44); key management: env-var keyring default, KMS/Vault option (OD-25); GeoIP: DB-IP Lite bundled, MaxMind optional (OD-35)
│  ├─ storage-durability.md   ingest WAL is not replicated (OD-40): put it on durable storage
│  ├─ ports-tls.md            8080/8081/9090, reverse proxy
│  ├─ upgrades.md             migrations, version skew, rollback
│  ├─ backups.md              runbooks per component; CH to local disk by default, S3 documented (OD-79)
│  ├─ observability.md        Prometheus, Grafana dashboards, alerts, OTel
│  ├─ scaling.md              roles, multi-node, workerd process count (default 1, OD-74) and resource limits
│  ├─ sso-scim.md             per IdP: Okta, Entra ID, Google, Keycloak
│  ├─ license.md              what AGPL-3.0 means for you (§9.8)
│  └─ troubleshooting.md      WAL full, CH down, workerd crash loop, stuck migrations
├─ performance.md             published budget table, measured values per release on the reference box; 1-node headline, multi-node also shown (OD-38)
├─ security.md                security model (trusted admins, untrusted end users, R-1), how to report a vulnerability
├─ CHANGELOG.md               server releases, API changes (oasdiff), SDK releases (Changesets)
└─ plan/                      this implementation plan; excluded from llms.txt, the docs MCP and the image
```

### 4.3 Generated references (markdown)

Every generated file starts with `<!-- generated by scripts/docs/<gen>.ts from <source>; do not edit -->`.

| Reference | Source of truth | Generator | Output |
|---|---|---|---|
| REST | `/api/v1/openapi.json` dumped by `mix ket.openapi.dump` | `scripts/docs/gen-rest.ts` (own, ~300 lines: one section per Op with method/path, permission, scope, confirm/dry-run flags, parameter table, request/response example, error codes; no third-party renderer) | `docs/reference/api/<tag>.md` + `docs/reference/api/README.md` index |
| API changelog | `oasdiff changelog` between the last release and `main` | release job | `docs/reference/api/changelog.md` |
| Edge/AI APIs | `server/priv/openapi/{ingest,flags,computed,ai}.yaml` | same `gen-rest.ts` | `docs/reference/{ingest,flags,computed,ai}.md` |
| Script API | `packages/script-types/src/*.d.ts` (TSDoc on every member) | `scripts/docs/gen-script-ref.ts` (ts-morph: one file per global and per hook ctx type; signatures printed in full so no hover is needed); fallback TypeDoc + `typedoc-plugin-markdown` | `docs/reference/scripts/**.md` |
| Hooks catalog | `packages/script-types/hooks.json` (scripting plan emits) | `scripts/docs/gen-hooks.ts` | `docs/reference/hooks.md` (id, sync / `.background` variant (R-5), class, deadline, ctx type, allowed bridge ops) |
| MCP | `mix ket.mcp.dump` → `mcp.json` (tools with JSON Schemas, resources, prompts) | `scripts/docs/gen-mcp.ts` | `docs/reference/mcp.md` (one section per tool group) |
| Errors / permissions / env vars / metrics / webhook events | Elixir registries dumped by `mix ket.docs.dump` → `registry.json` | `scripts/docs/gen-registries.ts` | `docs/reference/{errors,permissions,config,metrics,webhook-events}.md` (errors keyed by `#<code>` anchors, §3.4) |
| CLI | `packages/cli` command definitions | `scripts/docs/gen-cli.ts` | `docs/reference/cli.md` |
| SDK references | TSDoc in `packages/sdk-js`, `packages/sdk-react` | TypeDoc + `typedoc-plugin-markdown`; other languages: per-language markdown generators | `docs/reference/sdk/<lang>.md` |
| Packed format | `packages/wire/SPEC.md` | copied | `docs/reference/packed-format.md` |
| `llms.txt` | the `docs/` tree minus `plan/` | `scripts/docs/gen-llms.ts` (title + first sentence per file, grouped by folder) | `docs/llms.txt` (committed); `llms-full.txt` built into the image only |

As built (#121): the REST and MCP references come from one Elixir generator, `mix ket.docs.gen` (`Ket.MCP.Reference`), because the MCP exposure, toolset and tool name of an Op live in the registry, not in the OpenAPI file. It reads the committed `server/priv/openapi/ket.json` (kept current by CI's `openapi` job) and writes one page per operation, `docs/reference/api/<tag>/<operationId>.md` (07 §7's one file per Op, so each stays far below 100 KB; edge operations included), `docs/reference/api/<tag>/README.md` and `docs/reference/api/README.md`; each Op page lists method and path, permission, scope, risk, confirmation, dry run, idempotency, approval gate, paging, long-running, deprecation, its MCP tool (linked), parameters (path, query, body), the first registry example input, the `200` example response (≤ 4 KB) and the error codes. The MCP reference is `docs/reference/mcp/README.md` (endpoint, protocol versions, toolsets, core tools, resources and templates, prompts) plus one page per toolset with every tool's arguments as `tools/list` shows them and a link to its REST page; stale pages are deleted on regeneration and `Ket.MCP.ReferenceTest` fails on drift. The script API reference is `node scripts/docs/gen-script-ref.mjs` (TypeScript 6.0.3 compiler API: TypeDoc ignores `declare global` members, S-D1): `docs/reference/scripts/README.md`, `globals.md` and one page per section of the `Ket` namespace, each declaration with its doc comment and full text. No `turbo run docs:gen`: root `pnpm docs:gen` runs the script reference, `mix ket.docs.gen` the rest. Not built in #121: the API changelog (release job), the edge/AI YAML references (the edge routes are already in `ket.json`), the errors/permissions/config/metrics registries, the CLI and SDK references, `packed-format.md` and `llms.txt` (#123).

All generators run in `turbo run docs:gen`. Generated files **are committed** (R-4: references live in the repo). CI job `docs` runs `docs:gen` and then `git diff --exit-code docs/` — a PR that changes an Op, a `.d.ts`, a hook, an MCP tool or a registry without regenerating fails.

### 4.4 Docs-as-code testing (CI job `docs`, 01 §3.4)

1. **Type-checked snippets**: `scripts/docs/check-snippets.ts` extracts every ` ```ts ` / ` ```tsx ` block from `docs/**/*.md` into `.snippets/*.ts` with an implicit `import type {} from "@ket/script-types"` / `@ket/js` and runs `tsc --noEmit`. Blocks may opt out with ` ```ts nocheck ` (counted; budget ≤ 5 % of blocks).
2. **Recipes are real code**: `docs/recipes/<slug>/{README.md,script.ts,test.ts,fixtures.json}`. `README.md` contains `<!-- include: script.ts -->` … `<!-- /include -->` markers; `docs:gen` copies the file between them, so GitHub shows the code and a stale copy fails the diff gate. `test.ts` is executed by `ket scripts test` against the scripts runtime in the e2e compose stack. The owner's four examples live here, normalized per 01 §15 and the owner answers: `utils`, `length`, `ctx.models(...)`, per-user data under `ctx.user` (OD-04; `ctx.spending` is the environment's), numeric priority with 5 = most urgent (OD-06), `utils.today()` in the project timezone (OD-07), epoch-ms.
3. **Executable HTTP examples**: ` ```bash exec ` blocks (curl) run against the compose stack with a seeded env and an `sk` key; responses validated against the OpenAPI schema of the called operation.
4. **Link check**: `lychee` over `docs/**/*.md` (relative links and `#anchors` on every PR; external links weekly, cached).
5. **Coverage**: every Op has a reference section with an example; every hook in `hooks.json` has at least one recipe or snippet; every error code has an anchor. Fails CI.

As built (#121): CI job `docs` runs `pnpm docs:check` and `node --test scripts/docs/test/docs.test.mjs`. (1) is `scripts/docs/check-snippets.mjs` over `docs/` without `docs/plan` (which keeps `scripts/ci/plan-types.mjs`) and without the generated references: blocks without imports type-check against the ambient `@ket/script-types` with the webworker lib; blocks with imports and every `tsx` block against the DOM lib with `@ket/*` resolved to the workspace sources (`@ket/ui-kit` to `server/priv/ui_kit/ket-ui-kit`), third-party modules typed `any`, a hook-only React stub and permissive intrinsic JSX (UI Kit TSX is Preact); a front matter block of a UI Kit email is skipped; the nocheck budget fails the job (no nocheck block today: the former browser fragments now import `init` and declare their free names). (4) is `scripts/docs/check-docs.mjs`, own code instead of `lychee`: relative links and `#anchors` (GitHub slugs, repeats `-1`, `<a id>`), each file ≤ 100 KB and a language on every fence (07 §7); external links are not checked. (5) holds for Ops (`Ket.MCP.ReferenceTest`: a REST page per Op, a section per MCP tool, examples come from the registry whose own test requires them). Not built in #121: recipes (2), `bash exec` blocks against compose (3), hook and error-code coverage.

### 4.5 Serving: help sheet, llms.txt, docs MCP

- The server image bundles `docs/` (without `plan/`) at `/app/docs` from the commit it was built from, so every install has docs matching its own version without maintaining versioned docs (latest only, OD-78; no archives).
- Phoenix serves, unauthenticated (docs contain nothing secret): `GET /docs/<path>.md` as `text/markdown; charset=utf-8`, `GET /llms.txt`, `GET /llms-full.txt`. Files are loaded into `persistent_term` at boot; ETag per file. No HTML rendering.
- **Dashboard help sheet**: `?` links in the dashboard point to `docs/<path>.md`; they open a right-side sheet that fetches the raw file and renders it with the lazy markdown chunk already used for agent messages (`react-markdown` + `rehype-sanitize`); relative links navigate inside the sheet. When `KET_DOCS_URL` is set (e.g. the repo's file browser), help links open `<KET_DOCS_URL>/<path>.md` in a new tab instead.
- **Docs MCP (OD-71)**: the same bundled files are MCP resources `ket://docs/<path>` plus a `docs_search` tool (BM25 index in ETS, 07 A11); the dashboard agent answers "how do I…" from them.
- Search for humans: the docs site's search (30 §9); the repo's own search and the agent also cover it.
- When `KET_DOCS_UPSTREAM` is set, `/docs/` is streamed to the docs container and the help sheet offers "Open in docs" (30 §13, §14.6); unset, the routes above serve the raw markdown as described (built by #609).

### 4.6 Docs budgets

| # | Metric | Budget | How measured |
|---|---|---|---|
| DP1 | `docs:gen` + all §4.4 checks | ≤ 3 min in CI (excluding the shared compose boot) | CI timing gate (warn) |
| DP2 | `GET /docs/<path>.md`, `GET /llms.txt` | p99 ≤ 5 ms (binary from `persistent_term`) | `k6/docs_raw` |

Answered
- No docs domain of Ket's own (OD-75); the docs site of R-50 renders the markdown (30); docs are public in the repo, on the site and on each install's `/docs/*.md`.
- The image bundles the docs of its own commit; the site keeps one version per release line (R-50 supersedes OD-78 there).

Risks
- Generated reference quality depends on TSDoc/Op descriptions written by subsystem teams; the coverage gate forces their presence but not good prose.
- Plain markdown has no type hovers or playground. Mitigation: references print full signatures and one example per member; recipes are runnable with `ket scripts test`.
- Committed generated files make PR diffs larger. Mitigation: generated paths marked `linguist-generated` in `.gitattributes` so reviews collapse them.

---

## 5. Self-hosting

Self-hosting is the only deployment model (R-1) and Docker is the only supported packaging (OD-85): docker-compose for one node, Helm for Kubernetes. No bare-metal path beyond the single-file binaries and the `ket-setup` CLI that R-25 adds (11 §11–§12). Image: `ghcr.io/<org>/ket` on GHCR only (OD-83; `<org>` is the GitHub org that hosts the repo, fixed when the repo is created; no Docker Hub mirror).

### 5.1 docker-compose (v1)

`deploy/compose/docker-compose.yml` (sketch; image tags pinned at release):

```yaml
name: ket
services:
  ket:
    image: ghcr.io/<org>/ket:1.0.0
    environment:
      KET_ROLES: all
      KET_PUBLIC_URL: https://ket.example.com   # one hostname for dashboard, API, ingest and AI proxy (OD-86)
      KET_SECRET_KEY_BASE: ${KET_SECRET_KEY_BASE}
      KET_ENCRYPTION_KEYS: ${KET_ENCRYPTION_KEYS}
      KET_APP_DB_URL: file:/var/lib/ket/app.db
      KET_CH_URL: http://ket:${KET_CH_PASSWORD}@clickhouse:8123/ket
      KET_STORAGE_URL: file:///var/lib/ket/objects
    ports: ["8080:8080", "8081:8081"]           # 9090 admin stays internal
    volumes: ["ket-data:/var/lib/ket"]
    depends_on: { clickhouse: { condition: service_healthy } }
    healthcheck: { test: ["CMD", "/app/bin/ket", "rpc", "Ket.Health.ready!()"], interval: 10s }
    stop_grace_period: 30s                      # WAL flush + drain
  clickhouse:
    image: clickhouse/clickhouse-server:25.8    # LTS floor (OD-32)
    volumes: ["ch-data:/var/lib/clickhouse", "./clickhouse/ket.xml:/etc/clickhouse-server/config.d/ket.xml:ro"]
    ulimits: { nofile: { soft: 262144, hard: 262144 } }
    healthcheck: { test: ["CMD", "wget", "-qO-", "http://localhost:8123/ping"], interval: 5s }
volumes: { ket-data: {}, ch-data: {} }
```

- `deploy/compose/clickhouse/ket.xml`: small-node tuning (`max_server_memory_usage_to_ram_ratio` 0.5 when co-located, `mark_cache_size` 1 GiB, backups disk `backups` at `/var/lib/clickhouse/backups/`, `non_replicated_deduplication_window` per 01 §6.3).
- One public hostname (OD-86): `KET_EDGE_PUBLIC_URL` defaults to `KET_PUBLIC_URL`; the reverse proxy routes by path: `/i/*`, `/f/*`, `/c/*` → edge listener 8081; everything else, including `/ai/*`, → 8080 (which listener serves `/ai/v1` is 01/04's call; the route table in `compose.caddy.yml` follows it). A separate first-party ingest hostname stays possible by setting `KET_EDGE_PUBLIC_URL`, but is not the default.
- Optional overlays: `compose.postgres.yml` (Postgres 17), `compose.valkey.yml` (Valkey is optional, OD-44), `compose.garage.yml` (S3), `compose.caddy.yml` (TLS with automatic certificates and the path routes above), `compose.observability.yml` (Prometheus + Grafana with provisioned dashboards).
- `install.sh`: generates secrets (`openssl rand`), writes `.env`, prints the setup URL with the one-time setup token.
- Sizing table in `docs/self-hosting/requirements-sizing.md` (validated by k6 nightly on compose), Ket and CH on the same host: **4 vCPU / 8 GB / NVMe (reference hardware, OD-39) → 5k ev/s sustained, ~10M events/day** (01 §10.1; confirmed by benchmark before v1); 8 vCPU / 16 GB → ~12k ev/s **[est.]** (the earlier 30k figure was not measured; CH merges compete with ingest for the same cores, so scaling is below linear); above that, CH on its own host. The ingest WAL volume must be durable storage (no WAL replication, OD-40).

### 5.2 Helm (v1)

Chart `deploy/helm/ket` (workloads per 01 §10.2). `values.yaml` top-level keys:

```yaml
image: { repository, tag, pullPolicy }
roles:                       # each becomes a workload; replicas, resources, hpa, pdb, nodeSelector, tolerations
  edge:    { kind: StatefulSet, replicas: 2, wal: { size: 50Gi, storageClass: "" } }
  api:     { replicas: 2 }   # api,query,ai
  scripts: { replicas: 2, workerd: { mode: sidecar, processes: 1, resources: {} } }   # process count default 1 (OD-74); CPU/memory limits keep a buggy script from starving the node
  jobs:    { replicas: 1 }
  all:     { enabled: false }  # small clusters: one Deployment KET_ROLES=all + WAL PVC
appDb:     { url: "", existingSecret: "" }
clickhouse: { url: "", cluster: "", existingSecret: "" }   # external; Altinity or official operator documented; ClickHouse Cloud best-effort (OD-33)
storage:   { url: "s3://…", existingSecret: "" }
valkey:    { url: "" }
secrets:   { existingSecret: ket-secrets }   # KET_SECRET_KEY_BASE, KET_ENCRYPTION_KEYS, KET_ERLANG_COOKIE
ingress:   { host, tls, edgePaths: ["/i", "/f", "/c"] }   # one hostname, path-routed (OD-86)
monitoring: { serviceMonitor: true, prometheusRule: true, grafanaDashboards: true }
migrations: { hook: pre-upgrade }       # Job running `bin/ket eval Ket.Release.migrate()`
networkPolicy: { enabled: true }        # scripts sidecar egress deny-all: script egress goes through the bridge (Ket.Egress logging, timeouts)
```

- ClickHouse is external in the chart; docs cover the Altinity operator (Apache-2.0, 0.25.x as of 2025-12) ([repo](https://github.com/altinity/clickhouse-operator)) and ClickHouse Inc.'s official operator ([blog](https://clickhouse.com/es/blog/clickhouse-kubernetes-operator)). We do not bundle a CH subchart (stateful DB lifecycles belong to operators).
- CI: `helm lint`, kind install + smoke (01 §3.4), `kubeconform` on rendered manifests, chart-testing upgrade test from previous chart version.
- As built (Milestone F, #126): the chart follows the keys above with these differences. workerd runs inside the scripts container (`KET_WORKERD_MODE=nocgroup`, bounded by the pod limits; no sidecar mode, `roles.scripts.workerd` has `processes` only), so the NetworkPolicy allows HTTP in, Erlang distribution (EPMD 4369 and a fixed `cluster.distPort`, default 9100) and the admin port within the release, without a separate sidecar egress rule. `roles.all` is a StatefulSet (it needs the WAL volume). The migrate Job runs `ket schema up` (`migrations.hook` default `pre-install,pre-upgrade`) and the pods get `KET_AUTO_MIGRATE=false`. `upgrade.drainDelayMs`/`terminationGracePeriodSeconds`/`maxSurge`/`maxUnavailable` set the rolling behaviour (§6). The `monitoring.*` objects read their rules and dashboards from the chart's `files/`, which #125 fills (empty until then). The image repository defaults to `ket` (set `image.repository`); the pod runs as non-root with `fsGroup: 999`. CI runs `deploy/helm/check.mjs` (`helm lint --strict` and `helm template` of three value sets with assertions; helm 4.3.2 pinned in `deploy/helm/mise.toml`, the `helm` job); the kind install, kubeconform and chart-testing upgrade runs are not built.

### 5.3 Instance setup, admin settings

- First boot with empty app DB: Ket logs a one-time setup token (`ket_setup_…`, 24 h) and serves `/setup`; the first member created there gets `members.instance_role = 'admin'`. `bin/ket eval 'Ket.Release.create_admin("a@b.c")'` exists for headless installs.
- Instance settings precedence: env var (locked, shown read-only) > `instance_settings` row > default.

```sql
CREATE TABLE instance_settings (
  key         text PRIMARY KEY,          -- 'signup.policy', 'auth.oauth.github', 'smtp', 'retention.default_days'
  value       jsonb NOT NULL,            -- secrets inside are envelope-encrypted fields (Ket.Vault)
  updated_by  text,                      -- mem_…
  updated_at  timestamp(6) NOT NULL
);
```

Settings (v1): signup policy (`closed | invite_only | open | domain_allowlist`, default `invite_only`), OAuth providers (Google, GitHub client ids/secrets), SMTP, default retention, dashboard feature toggles, AI log level default (OD-55), agent Fast/Smart model mapping (OD-66), legal links (terms/privacy URLs for the login page).

Answered
- Image `ghcr.io/<org>/ket`, GHCR only (OD-83).
- Docker only; no single binary or bare-metal path (OD-85).

Risks
- Compose users run CH and Ket on one host with default kernel settings; misconfigured `nofile`/memory leads to CH OOM. Mitigation: `bin/ket doctor` preflight (ulimits, disk, cgroup delegation, CH reachability, clock skew) printed at boot and on `/admin/health`.

---

## 6. Upgrades and migrations

- **Release command**: `bin/ket eval "Ket.Release.migrate()"` runs (1) app DB migrations (`Ecto.Migrator` on `Ket.Repo.impl()`), (2) ClickHouse migrations (`Ket.CH.Migrator`), (3) data backfill registrations (Oban jobs, resumable). Idempotent; takes a migration lock row in `schema_migration_locks` (insert-unique, TTL 15 min — no advisory locks per 01 §5.3).
- **Expand/contract**: schema changes that remove or rename columns span two minor releases: release N adds (expand) and writes both; release N+1 reads new only; release N+2 drops (contract). Migration files are tagged `@phase :expand | :contract`; CI test fails if a `:contract` migration ships in the same minor as code that still reads the old column (checked via `Ket.Migration.Contract` annotations + grep test).
- **Version skew**: in a cluster, nodes on N and N-1 (minor) MUST interoperate: PubSub/`:erpc` payloads are versioned structs with tolerant decoding; Oban job args are additive; workerd host bundle ships with the image and is per node. Skew > 1 minor is refused at cluster join (`Ket.Cluster` compares `release_version` metadata).
- **Boot guard**: a node refuses to start if the DB schema is at a version newer than its code knows and newer migrations are tagged `:contract` (rollback past a contract is unsafe); otherwise it starts with a warning.
- **Rolling order** (Helm pre-upgrade Job then): jobs → scripts → api → edge (edge last because it holds WAL; each edge pod drains: stop accepting, flush WAL to CH, exit within `terminationGracePeriodSeconds` 60 s; SDKs retry on 503).
- **Single node**: `docker compose pull && docker compose up -d`: container stops (WAL flushed or persisted on the volume, replayed on boot), migrates on boot (`KET_AUTO_MIGRATE=true` default for compose), ready ≤ 60 s typical. Ingest during downtime is buffered by SDKs (retry with backoff; browser SDK keeps ≤ 1k events in IndexedDB per ingest plan).
- **Upgrade path**: any minor → any later minor in the same major directly (migrations are cumulative); majors require upgrading to the last minor of the previous major first. Documented per release with a "pre-flight" check: `bin/ket eval "Ket.Release.check_upgrade(\"2.0.0\")"`.
- **Rollback**: image rollback is supported if no `:contract` migration ran since; otherwise restore from backup (§7). Every release notes "rollback-safe: yes/no".
- **Upgrade tests in CI** (`upgrade` job, nightly + release): install previous release on compose with fixtures (events, flags, scripts, KV), upgrade to candidate, run assertions (row counts, flag eval results identical, script invocations succeed), then roll back image when rollback-safe and re-assert.

As built (Milestone F, #126): `Ket.Cluster.Drain` replaces OTP's `erl_signal_handler` for SIGTERM on release nodes: the node starts draining (readiness check `draining` down; the edge answers new ingest `503 unavailable` with `retry-after: 1`), waits `KET_DRAIN_DELAY_MS` (default 5000), then `:init.stop/0` stops the role subtrees in reverse order (listener, batchers flushing ≤ 10 s, the WAL committing); the next pod on the same PVC replays the WAL from the batchers' checkpoints. "Rolling upgrade loses no events" is proved in process by `test/ket/cluster/rolling_upgrade_test.exs` (writers through the real edge router retrying refused batches, drain, graceful log stop, a new log on the same directory: every acknowledged event is in the WAL exactly once). `Ket.Cluster.Skew` disconnects a joining node whose release is not the same major and within one minor (unparsable dev versions pass), comparing `Ket.Cluster.Skew.version/0` over `:erpc` on `nodeup`. Not built: the `@phase :expand | :contract` migration tags and their CI check, the boot guard, `check_upgrade/1`, the per-group rolling order (each workload rolls on its own; edge pods replace one at a time), the `upgrade` CI job and the kind `e2e/upgrade_*` runs.

Upgrade budgets (re-checked on the 4 vCPU reference; boot and migrations are I/O- and latency-bound, so unchanged): single-node downtime p95 ≤ 60 s (10 GB app DB SQLite, CH migrations metadata-only); rolling upgrade zero ingest errors beyond SDK retries (k6 during upgrade: < 0.1 % 5xx, all retried successfully). Measured by `e2e/upgrade_single` and `e2e/upgrade_rolling` (kind).

Answered
- No formal support window or LTS line (OD-80): fixes, security fixes included, land on `main` and ship in the next release; upgrading is the supported path, which is why every minor → later minor upgrade is tested.

Risks
- Long CH migrations (e.g., adding a materialized column to a 10 B row table) can take hours. Rule: CH migrations in releases must be metadata-only or run as background `ALTER … MATERIALIZE` jobs tracked in `/admin/upgrades`, never blocking boot.

---

## 7. Backups and restore

R-31 (13 Part A) adds Ket-made backups: plans per scope, the `.ketbak` format, S3/R2/HF/download destinations, restore and the `ket backup` commands; the restore drill below runs on them (#124). The provider-native methods in this table stay documented for operators who want PITR or continuous replication.

| Component | Method | Default schedule | RPO | RTO (10 GB app DB / 1 TB CH) | Owner of tooling |
|---|---|---|---|---|---|
| App DB: AlloyDB | provider automated backups + PITR | provider | ≤ 5 min | provider | operator |
| App DB: Postgres | pgBackRest or WAL-G (docs), or provider PITR | continuous WAL + daily full | ≤ 5 min | ≤ 30 min | operator; docs runbook |
| App DB: SQLite file | Litestream 0.5.x sidecar to S3 (continuous) **[verify stability; early 0.5.0 had S3 endpoint bugs fixed in 0.5.1+ ([notes](https://mtlynch.io/notes/hold-off-on-litestream-0.5.0/))]**; built-in fallback: Oban job `Ket.Ops.Jobs.SqliteSnapshot` runs `VACUUM INTO` hourly → `Ket.Storage` | continuous / hourly | ≤ 1 s / ≤ 1 h | ≤ 10 min | Ket (fallback job), docs (Litestream) |
| App DB: Turso remote | Turso point-in-time restore **[verify plan limits]** | provider | provider | provider | operator |
| ClickHouse | native `BACKUP DATABASE ket TO Disk('backups', …)` by default (local disk, OD-79) or `TO S3(...)` (documented, recommended once data matters); weekly full + daily incremental (`SETTINGS base_backup = …`); orchestrated by `Ket.Ops.Jobs.ClickhouseBackup` (jobs role) with status in `/admin/backups`. k8s alternative: Altinity `clickhouse-backup` ([repo](https://www.github.com/Altinity/clickhouse-backup)) | daily 02:00 UTC | ≤ 24 h (analytics) | ≤ 4 h per TB (restore is disk/network-bound; re-check on the 4 vCPU reference) | Ket job + docs |
| Object storage | S3 bucket versioning + lifecycle; FS backend: included in volume snapshots / `restic` (docs) | provider / daily | ≤ 24 h | proportional | operator |
| Ingest WAL | not backed up (transient; flushed to CH within seconds) | — | — | — | — |
| Encryption keys (`KET_ENCRYPTION_KEYS` env keyring by default, or KMS/Vault, OD-25) | **must be stored outside the backup set** (password manager / KMS); app DB backups are useless without them | on rotation | — | — | operator (docs warn loudly; `/admin/backups` shows key ids in use) |

- Consistency: app DB and CH backups are not transactionally consistent with each other; restore tolerates it (CH rows referencing deleted app entities are filtered at query time; flags/scripts live only in app DB).
- Restore runbooks per component in docs; `bin/ket eval "Ket.Release.restore_check()"` verifies schema versions, key ids present, CH tables readable after restore.
- Optional lower analytics RPO **[added, later]**: archive sealed WAL segments to object storage (`kind: wal-archive`) before deletion; restore replays them into CH (dedup tokens make it idempotent). Gives minutes-level RPO for events without CH replication.
- **Restore drill in CI** (`backup-drill`, weekly): compose stack with fixtures → run all backup jobs → destroy volumes → restore into fresh stack → assert row counts, checksums of `events` sample (`cityHash64` aggregates), flag evaluations identical, scripts deploy. Records RTO; regression > 20 % flags the run.
- As built (Milestone H, #124): the drill is `scripts/backup-drill/drill.mjs` on `deploy/compose/backup-drill.yml`, run by the workflow `backup-drill.yml`; decisions and what it asserts in 13 §8.8. The workflow is manual like every workflow here (R-25), with the weekly cron as a comment. `ket backup check` replaces the `Ket.Release.restore_check()` planned above: it runs in the image like every `ket` command, needs no node, and also compares two instances.
- Backup budgets: CH backup must not raise ingest p99 above P1 (backup runs with `max_backup_bandwidth` **[verify setting name]** throttling); measured in the nightly k6 run that overlaps a backup window.

Answered
- CH backups default to local disk, S3 documented (OD-79). Because local disk shares the failure domain, `/admin/backups` and `bin/ket doctor` show a standing warning "backups on the same disk as data" until an S3 target (or a disk on another volume) is configured; `docs/self-hosting/backups.md` shows the S3 setup.

Risks
- Native CH incremental backups depend on the base backup; deleting a base breaks the chain. The backup job manages retention as chains (full + its incrementals), never single files.

---

## 8. Observability of Ket itself

### 8.1 Metrics

- Definitions in `Ket.Telemetry.Metrics` (`Telemetry.Metrics` structs), reporter **Peep** (`{:peep, "~> 4.0"}`), exposition at `:9090/metrics` (`Peep.Prometheus.export/1`), plus `telemetry_poller` for VM stats. Histograms use Peep distributions with explicit buckets aligned to budgets (e.g., ingest `[0.5, 1, 2, 5, 10, 20, 50, 100] ms`).
- Cardinality rules: labels never include `env_id`, `user_id`, key ids, or event names; per-env numbers live in CH (`events`, `script_invocations`, `ai_requests`) and are shown in the dashboard, not Prometheus. Allowed labels: `node`, `role`, `route`, `op`, `status_class`, `queue`, `table`, `provider`, `pool`, `hook_class`.
- Core metric families (names per 01 §15): `ket_ingest_events_total`, `ket_ingest_request_duration_ms`, `ket_ingest_wal_bytes`, `ket_ingest_batcher_flush_duration_ms`, `ket_ch_insert_errors_total`, `ket_query_duration_ms`, `ket_flags_eval_duration_ms`, `ket_ai_proxy_overhead_ms`, `ket_ai_streams_active`, `ket_scripts_invoke_duration_ms`, `ket_scripts_cold_loads_total`, `ket_scripts_process_restarts_total`, `ket_bridge_call_duration_ms`, `ket_shard_call_duration_ms`, `ket_oban_queue_depth`, `ket_oban_job_latency_ms`, `ket_api_request_duration_ms`, `ket_cfg_propagation_ms`, `ket_vm_memory_bytes`, `ket_vm_run_queue`, `ket_backup_last_success_timestamp_seconds`.
- Overhead budget: telemetry handlers ≤ 1 µs per event on hot paths (`bench/telemetry_overhead.exs`, fails if the ingest micro-bench regresses > 2 % with handlers attached vs detached).

### 8.2 Traces and logs

- OpenTelemetry: `opentelemetry_api`, `opentelemetry`, `opentelemetry_exporter`, instrumentation for Phoenix, Bandit **[verify `opentelemetry_bandit`]**, Ecto, Oban, Finch **[verify]**. Off unless `KET_TELEMETRY_OTLP_ENDPOINT` is set. Per-env OTLP export of script invocations, AI spans and script logs, and the OTLP receiver for customer telemetry, are 12 §6 (R-30, #235–#238), not this section.
- Sampling: parent-based; default 1 % for `/api/v1`, 0.1 % for AI proxy; ingest and flag eval are **not** traced per request (batch-level spans only: batcher flush, CH insert). Errors always sampled (tail rule in collector config documented).
- Propagation: `traceparent` into workerd `/invoke` (host worker attaches to bridge calls), outbound provider/webhook/connector calls, and CH `log_comment`.
- Logs: JSON (01 §12) to stdout; docs show Loki/Vector/Fluent Bit configs.

### 8.3 Shipped dashboards and alerts

- `deploy/grafana/*.json` (provisioned by compose overlay and Helm `grafanaDashboards`): Overview (RED per role), Ingest (accept rate, p99, WAL depth, flush lag, CH errors), Query, Flags, AI proxy (streams, overhead, provider errors), Scripts (invocations, cold loads, kills, breaker opens, bridge latency), Jobs (Oban depth/latency/failures), BEAM (schedulers, memory by type, message queue max, binary memory), ClickHouse (from CH's own `/metrics` endpoint), App DB.
- `deploy/prometheus/ket-rules.yaml` (PrometheusRule in Helm):

| Alert | Condition | Severity |
|---|---|---|
| `KetIngestP99High` | `ingest_request_duration_ms` p99 > 10 ms for 10 m (01 P1 p99; re-based by 01) | warning |
| `KetWalFilling` | `ingest_wal_bytes / max` > 0.6 for 5 m (0.8 → critical) | warning/critical |
| `KetClickHouseInsertFailing` | insert errors > 0 for 5 m | critical |
| `KetFlagEvalP99High` | > 3 ms for 10 m | warning |
| `KetConfigPropagationSlow` | p99 > 1 s for 10 m | warning |
| `KetObanBacklog` | queue latency > 60 s for 10 m | warning |
| `KetWorkerdRestarts` | > 5 in 5 m per node | warning |
| `KetNodeDown` | `up == 0` 2 m | critical |
| `KetDiskLow` | < 15 % free on WAL/CH volumes | critical |
| `KetBackupStale` | last success > 26 h | warning |
| `KetCertExpiry` | < 14 d | warning |

- Dogfooding (01 §12) optional: crashes/events of Ket itself into a designated env.

- Built-in metrics view: `/admin/health` shows the last 1 h from the same Peep store (in memory) for compose users without Prometheus.

As built (Milestone I, #125). Metrics stay in `Ket.Telemetry` (Peep 5, names `ket_*` as Peep exports them, so dots become underscores and no `_total` is appended). Added families: `ket_http_requests_total{route,status_class}` and `ket_http_request_duration_ms{route}` from Bandit's `[:bandit, :request, :stop]` on both listeners (`route` is a fixed group, never the path), `ket_ingest_request_duration_ms`, `ket_api_request_duration_ms`, `ket_ai_requests_total{status,api_type}`, `ket_ai_proxy_overhead_ms`, `ket_ai_request_duration_ms`, `ket_repo_{pg,lite}_{query,queue}_duration_ms` (one family per adapter: the repos' telemetry prefixes differ), `ket_oban_job_{latency,duration}_ms{queue}`, `ket_oban_job_failures_total`, `ket_build_info{version,otp}`, `ket_ingest_wal_max_bytes`, `ket_node_disk_free_ratio{volume}` (WAL and data volumes, disksup, polled every 15 s on every node) and the VM memory types and system counts. Traces: `Ket.Telemetry.Otel` builds the SDK config in `config/runtime.exs` (`traces_exporter: :none` unless `KET_TELEMETRY_OTLP_ENDPOINT` is set, which also fixes the SDK default of exporting to localhost:4318), OTLP/HTTP protobuf through the batch processor, resource `service.name=ket`; instrumentation is Bandit, Ecto (both repos) and Oban, attached at start only when export is on (opentelemetry_phoenix stays unused: there is no Phoenix endpoint). Sampling is `parent_based` with `Ket.Telemetry.Otel.Sampler` for roots: by `url.path`, edge prefixes and admin probes never, `/ai/` at `KET_TELEMETRY_AI_SAMPLE_RATIO` (0.001), the rest and root Oban jobs at `KET_TELEMETRY_SAMPLE_RATIO` (0.01), other roots (queries outside a request) never; error traces are kept by a collector tail rule (`deploy/otel/collector.yaml`, needs ratio 1). Shipped files: `deploy/grafana/ket-*.json` (ten dashboards generated by `deploy/grafana/generate.mjs`, datasource and node variables), `deploy/grafana/provisioning/`, `deploy/prometheus/ket-rules.yaml` (a plain rules file; the Helm chart, #126, wraps the same groups in a PrometheusRule and the dashboards in ConfigMaps), `deploy/prometheus/prometheus.yml` and the compose overlay `deploy/compose/monitoring.yml` (Prometheus v3.5.0, Grafana 12.1.1, ClickHouse `<prometheus>` on :9363). Every `ket_*` name in the dashboards and rules is checked against the metric definitions by `Ket.TelemetryShippedTest`; an export to a fake OTLP collector is `Ket.Telemetry.OtelTest`. Op `admin.telemetry` returns the per-family snapshot of the answering node and the export settings (endpoint redacted). Not built: `KetConfigPropagationSlow` (no propagation metric exists yet), batch-level ingest spans, `ket_ai_streams_active`, `ket_scripts_cold_loads_total`, `ket_shard_call_duration_ms` and the `/admin/health` 1 h history view (the dashboard page is UI work); Railway's fallback of Ket's own traces to Railway's receiver when the endpoint is unset (27 §16) plugs into `Ket.Telemetry.Otel.config/1`.

Risks
- Peep is a smaller project than the Prometheus client libs; fallback is `telemetry_metrics_prometheus_core` with the same metric definitions (swap is one module).

---

## 9. Platform operations

### 9.1 Multi-region

- One cluster per region; no cross-region Erlang mesh (01 §7). Running Ket in several regions = independent installs (separate orgs/data). Docs explain the trade-off. There is no hosted cloud, so no cells, data-region pinning or global control plane (R-1).
- Remote edge **[added, later]**: an `edge`-only deployment in another region that WALs locally and ships RowBinary batches to the home region's CH over HTTPS, using the anti-entropy poll (01 §5.5 item 7) for config. Gives low-latency ingest/flag eval globally without a cross-region mesh.

### 9.2 Usage metering, quotas, billing — removed

Removed by R-1 (OD-81, OD-82): no meters, `usage_records` table, quota snapshots, quota enforcement (`429 quota_exceeded` on ingest/AI/scripts), Stripe export, `billing_accounts`, `org_entitlements` or plans. Operational volume (events/day, AI spend, script CPU) is already visible in the analytics, AI and scripts pages from their own CH tables; overload protection is rate limits and resource limits, not quotas. Feature gating by edition does not exist: every feature is in the AGPL build.

### 9.3 SSO, SAML, SCIM [added]

- **OIDC (v1)**: `oidcc` (Erlang Ecosystem Foundation OpenID library) **[verify current version/certification]**; per-org `sso_connections` (issuer, client id, encrypted client secret, claim mappings). Flow: `/sso/:orgSlug` → IdP → `/oauth/oidc/callback` → JIT member creation (if enabled) with default role → session.
- **Verified domains**: `verified_domains` (org, domain, DNS TXT token `ket-verification=<token>`, verified_at); enables "users with @acme.com must use SSO" and SSO discovery from the login email.
- **Enforced SSO**: org setting; password/magic-link logins for that org's members rejected with `403 sso_required` (instance admins and break-glass owner accounts exempt, audited).
- **SAML (later)**: `ex_saml` (SP library derived from Samly, IdP list includes Okta, Entra ID, Google, Keycloak) ([repo](https://github.com/docJerem/ex_saml)) **[verify maintenance and XML signature handling]**. Fallback: document an IdP broker (Keycloak/Authentik/Zitadel) that speaks SAML to the customer IdP and OIDC to Ket — zero SAML code in Ket.
- **SCIM 2.0 (later)**: in-house, RFC 7643/7644 subset: `/scim/v2/Users` (GET list with `filter=userName eq "…"`, GET, POST, PUT, PATCH `active`, DELETE), `/scim/v2/Groups` (GET, POST, PATCH members, DELETE), `/scim/v2/ServiceProviderConfig`, `/ResourceTypes`, `/Schemas`. Auth: `ket_sat_` token with scope `scim:write` bound to one org. Groups map to `teams`; `team_role_mappings` grant org/project roles. Deprovision = disable member + revoke sessions/PATs/MCP tokens in one transaction. Tested against the Okta and Entra SCIM validators in CI (recorded fixtures) **[verify validator availability]**.

DDL (Postgres shown; SQLite mapping per 01 §5.3):

```sql
CREATE TABLE sso_connections (
  id             uuid PRIMARY KEY,              -- sso_
  org_id         uuid NOT NULL REFERENCES orgs(id),
  protocol       text NOT NULL CHECK (protocol IN ('oidc','saml')),
  config         jsonb NOT NULL,                -- issuer/metadata url, client_id, mappings
  secret_enc     bytea,                         -- Ket.Vault envelope
  jit_enabled    boolean NOT NULL DEFAULT true,
  default_role   text NOT NULL DEFAULT 'member',
  enforced       boolean NOT NULL DEFAULT false,
  inserted_at    timestamp(6) NOT NULL,
  updated_at     timestamp(6) NOT NULL
);
CREATE TABLE verified_domains (
  id           uuid PRIMARY KEY,                -- dom_
  org_id       uuid NOT NULL REFERENCES orgs(id),
  domain       text NOT NULL UNIQUE,
  token        text NOT NULL,
  verified_at  timestamp(6),
  inserted_at  timestamp(6) NOT NULL
);
CREATE TABLE teams (
  id           uuid PRIMARY KEY,                -- tea_
  org_id       uuid NOT NULL REFERENCES orgs(id),
  name         text NOT NULL,
  external_id  text,                            -- SCIM group id
  inserted_at  timestamp(6) NOT NULL,
  updated_at   timestamp(6) NOT NULL,
  UNIQUE (org_id, name)
);
CREATE TABLE team_members (
  team_id      uuid NOT NULL REFERENCES teams(id),
  member_id    uuid NOT NULL REFERENCES members(id),
  inserted_at  timestamp(6) NOT NULL,
  PRIMARY KEY (team_id, member_id)
);
CREATE TABLE team_role_mappings (
  id           uuid PRIMARY KEY,
  team_id      uuid NOT NULL REFERENCES teams(id),
  project_id   uuid REFERENCES projects(id),     -- null = org-level role
  role         text NOT NULL,
  inserted_at  timestamp(6) NOT NULL
);
-- one mapping per (team, scope); expression index works on PG and SQLite
CREATE UNIQUE INDEX team_role_mappings_scope
  ON team_role_mappings (team_id, coalesce(project_id, '00000000-0000-0000-0000-000000000000'));
```

On SQLite the coalesce literal is the 16-byte zero BLOB (`zeroblob(16)`); `Ket.Migration` emits the right literal per dialect.

As built (Milestone F, #126): OIDC is an in-house relying party over `:public_key` (`Ket.Accounts.OIDC`, like `Ket.Revenue.JWS`), not `oidcc`: discovery (the issuer must match exactly), authorization code with PKCE S256, `state` and `nonce` sealed in a 10-min `ket_sso` cookie scoped to `/oauth/oidc/callback` (`SameSite=Lax`), token exchange (`client_secret_basic` default or `client_secret_post`) through `Ket.Egress`, and full ID token validation (RS256/384/512, ES256/384 by `kid` from the JWKS; `iss`, `aud`/`azp`, `exp`, `iat` within 10 min, `nbf`, `nonce`, `sub`). Routes: `GET /api/v1/session/sso/:org_slug` (302 to the IdP; the SPA's `/sso/:orgSlug` goes there), `GET /oauth/oidc/callback` (sets `ket_session` with `auth_method: "sso"`, errors 302 to `/login?sso_error=<code>`), `POST /api/v1/session/sso/discover` `{email}` (the org of a verified domain). `sso_connections` adds `name`, `secret_kid`, `enabled`, `last_login_at`; `config` holds `issuer`, `client_id`, `scopes`, `token_auth`, `email_claim`, `name_claim`, `groups_claim`, `role_map` (group → admin/member/viewer, the highest wins at each sign-in, owners keep theirs, audited `members.sso_role`), `require_email_verified` (default true), `allowed_domains`. `verified_domains` adds `checked_at`; a check that no longer finds the TXT record unverifies the domain. Provisioning: a member of the org signs in; a Ket account outside the org joins only when the email's domain is verified for the org; otherwise JIT when enabled (audited `members.jit`). Enforced SSO refuses password sign-in for members of the org (owners pass, audited `auth.sso_bypass`; there is no separate instance-admin exemption) and password sessions on the org's Ops and live tail (`403 sso_required`). Ops: `sso_connections.list|get|create|update|delete|test`, `verified_domains.list|create|verify|delete` (`members:read`/`members:admin`, writes `sensitive`). Dashboard: `/:org/settings/sso`, `/:org/settings/security`, "Continue with SSO" on `/login`. Tested against an in-process fake IdP (`test/support/fake_idp.ex`). SAML, SCIM, teams and IdP-initiated sign-in are not built (the `protocol` enum keeps `saml` for them).

Auth budgets: SSO callback → session p99 ≤ 300 ms excluding IdP; SCIM request p99 ≤ 100 ms; deprovision → all sessions/tokens revoked on all nodes p99 ≤ 1 s (01 P8 key revocation path).

### 9.4 Instance admin console

Covered by `/admin/*` routes (§2.5). Backend Ops under `admin.*` (`admin.nodes.list`, `admin.queues.retry`, `admin.runtime.restart_process`, `admin.settings.update`, `admin.orgs.create`, `admin.orgs.delete`), callable over REST with an instance admin's `pat`/`sat` like every other Op (R-3), permission `instance:admin`, audited with `org_id = null` → requires `audit_entries.org_id` nullable or a reserved instance org id **[decide in 01; plan proposes reserved `org_00000000000000000000000000`]**.

As built (Milestone B, #104): Op names are two segments (`Ket.Op`), so the admin Ops are `admin.health` (this node: version, roles, failed roles, uptime, memory; cluster nodes per role; readiness checks with reasons; Oban job counts per queue and state) and `admin.config` (the boot config redacted by `Ket.Config.redact/1` plus the `KET_*` names; `audit_read`). Both are `scope: :org`, `exposure: [:rest]`, permission `instance:admin` (org owner/admin), so they are audited under the org that the caller acts in instead of a reserved instance org; vault and plugin admin reuse `vault.*` / `plugins.*`. The dashboard's `/admin` (nodes), `/admin/health` (checks, admin-port probe and `/metrics` URLs), `/admin/queues` and `/admin/settings` (config dump, vault status and rewrap, plugins and reload) act in the member's first org that grants `instance:admin`; without one `/admin` is the 404. Node restarts stay loopback-only on the admin port (no Op); runtime, ClickHouse, storage, backups, editable instance settings, org create/delete and upgrades wait for their backends.

### 9.5 Phone-home — removed

Dropped: Ket is an in-house tool (R-1) and has no domain to receive reports (OD-75). Ket makes no outbound calls of its own beyond those the owner configures (providers, webhooks, SMTP, esm.sh at script deploy, OD-76).

### 9.6 Testing strategy

| Layer | Tool | Scope | Where / when | Gate |
|---|---|---|---|---|
| Elixir unit/integration | ExUnit; `Ecto.Adapters.SQL.Sandbox` (PG), per-test DB file or sandbox for libSQL **[verify `ecto_libsql` sandbox support]**; `Ket.CHCase` with per-test CH database | contexts, Ops, plugs | PR, matrix per 01 §3.4 | fail |
| Property-based | StreamData | wire codec round-trip, ID encode/decode, flag bucketing distribution (χ² within tolerance), query compiler env-isolation fuzz (generated ASTs never produce SQL without the env filter), webhook signature verify, rule compiler equivalence vs reference interpreter | PR | fail |
| Contract: SDK ↔ server | golden vectors (`packages/wire`), shared JSON test suite `packages/contract-tests` (identify/alias/flags cases with expected results) executed by every SDK against a real Ket in compose | PR touching SDKs/ingest/flags | fail |
| Contract: REST ↔ OpenAPI | `open_api_spex` response assertions in controller tests + Schemathesis fuzzing of `/api/v1` against `openapi.json` | PR (subset), nightly (full) | fail on 5xx / schema violations |
| Contract: runtime ↔ bridge | vitest + real workerd + booted Elixir node (01 §3.4 `runtime`) | PR | fail |
| Script types ↔ runtime | type tests (`expect-type`) for `@ket/script-types`; runtime conformance: every `.d.ts` member has an implementation test | PR | fail |
| Frontend unit | Vitest + Testing Library; MSW handlers generated from OpenAPI examples | PR | fail |
| E2E | Playwright against compose with seeded fixtures; critical journeys: signup → project → SDK snippet → first event visible in live tail; create flag → evaluate via `/f/v1`; write script → test → deploy → trigger → effect visible; crash with source map → symbolicated issue; AI request through mock provider → request log; agent run with confirmation; DSR delete; upgrade banner | PR (label) + nightly | fail |
| Visual regression | Playwright `toHaveScreenshot` on 30 key screens × light/dark | nightly | review on diff |
| a11y | `@axe-core/playwright` on every route | e2e | zero serious/critical |
| Load | k6 scenarios per 01 §11 + §2.12/§3.5 of this file | nightly + release | thresholds |
| Soak | 6 h at 70 % (01 §11.3) + SPA heap soak (UP14) | weekly | thresholds |
| Chaos | Toxiproxy between Ket and CH/app DB/providers/S3 (latency, resets, blackhole); `kill -9` of nodes and workerd processes; `tc netem` partition between nodes; disk-full on WAL volume | v1, nightly on kind | invariants: no acked event lost, hooks degrade per class, anti-entropy ≤ 15 s |
| Upgrade / rollback | §6 | nightly + release | fail |
| Backup drill | §7 | weekly | fail |
| Security | sobelow, `mix deps.audit`, `pnpm audit`, Trivy (01), OWASP ZAP baseline scan against compose | PR (static) / nightly (ZAP) | high findings fail |
| Agent evals | recorded model fixtures / replayed responses only; no live-model calls in CI, $0/month (OD-72); live evals run by hand with a developer's own key | PR touching agent prompts/tools + nightly | fail on regression vs fixtures |
| API parity | `Ket.Ops.ParityTest` (§3.1, R-3) | PR | fail |
| Docs | §4.4 | PR | fail |

Tsung is not used: k6 covers HTTP/WS/binary bodies with thresholds in code and shares fixtures with the JS SDK; one load tool keeps CI simple.

### 9.7 Release process and versioning

- Trunk-based; `main` always releasable; releases are tags on `main`. Toward v1 the work runs as parallel tracks into one v1 release with no date (OD-88). A `release/X.Y` branch is cut only when a hotfix must ship while `main` holds unreleasable work.
- Server: SemVer `X.Y.Z` for image + Helm chart (chart `appVersion` = server version; chart `version` bumps independently for chart-only fixes). MAJOR = breaking upgrade path, config removal, or API major removal.
- Artifacts: multi-arch (amd64, arm64) image `ghcr.io/<org>/ket` (OD-83), signed with cosign (keyless, GitHub OIDC) **[added]**, SBOM (syft, SPDX) attached, provenance attestation; Helm chart as OCI artifact on GHCR.
- Channels: `stable` (tags), `edge` (nightly from `main`, `:edge` tag).
- SDKs and npm packages: Changesets, independent SemVer, published from CI with npm provenance. `@ket/script-types` releases follow server minors (types for new hooks ship with the server that runs them).
- Release checklist (automated in `release.yml`): all gates green on the release commit, upgrade test from previous 2 minors, backup drill within 7 d, perf report generated on the reference box (01 §11.3) and written into `docs/performance.md`, changelog assembled into `docs/CHANGELOG.md` (server + oasdiff + Changesets), "rollback-safe" flag computed from migration phases.
- Support: no formal support window (OD-80). Fixes, security fixes included, ship in the next release from `main`; no backports by policy.

### 9.8 Licensing (AGPL-3.0, R-6)

Ket's own code (server, runtime host, dashboard, docs, deploy files) is licensed **AGPL-3.0-only** (OD-01). `LICENSE` at the repo root, SPDX headers (`SPDX-License-Identifier: AGPL-3.0-only`) in source files, checked by CI (`reuse lint`).

What it means for a self-hoster (this is the plan's reading for `docs/self-hosting/license.md`, not legal advice; confirm with counsel before v1):

| You… | Obligation |
|---|---|
| run Ket unmodified, for any purpose (internal or commercial) | none beyond keeping the license and notices; you do not have to publish anything |
| modify Ket (server, runtime host, dashboard) and run it | AGPL §13: you must offer the **complete source of your modified version** to every user who interacts with it over the network: dashboard members, API/MCP clients, and share-link viewers. Ket makes this one setting: `KET_SOURCE_URL` (default: upstream repo at the running tag) is shown in the dashboard footer, the login page, `/s/*` pages and `GET /api/v1/instance` → `source_url`. A modified build must point it at its fork. |
| distribute the image or a fork to someone else | GPL-style §6: ship or offer the corresponding source under AGPL-3.0 |
| write TypeScript scripts, call the REST/MCP APIs, use the SDKs over HTTP | the plan treats these as separate programs talking to Ket over a defined interface, not modifications of Ket; their license is yours to choose |
| load Elixir hook modules into the server (OD-08) | they run inside the same BEAM and call Ket internals: treat them as modifications covered by AGPL §13 (offer their source to the network users above) |

Third-party components (all must be AGPL-3.0-compatible):

| Item | License | Implication |
|---|---|---|
| workerd | Apache-2.0 | compatible (Apache-2.0 → GPLv3-family); vendored binary, keep NOTICE |
| ClickHouse | Apache-2.0 | separate process; fine |
| uPlot, Monaco, TanStack, Base UI, `react-markdown` | MIT | fine |
| coss ui | **[verify license]** | source copied into `packages/ui`; keep its notice |
| ECharts | Apache-2.0 | keep NOTICE |
| `open_api_spex` | MPL-2.0 | compatible (MPL §3.3 allows combining with GPL-family); modifications to its own files stay MPL |
| `anubis_mcp` | LGPL-3.0 | compatible with AGPL-3.0; the earlier linking question is moot because Ket itself is copyleft. Usable as a dependency (01 risk can close) |
| GeoIP DB (DB-IP Lite, bundled, OD-35) | CC BY 4.0 **[verify]** | data, not code; attribution in UI footer and docs |
| MaxMind GeoLite2 (optional, OD-35) | EULA forbids redistribution in the image **[verify]** | only as user-supplied file (`KET_GEOIP_DB`) |

Added (Milestone F, owner item 3n): the dashboard vendors the Twemoji graphics (jdecked/twemoji v17.0.3, CC BY 4.0: attribution in NOTICE and `apps/web/public/emoji/LICENSE-GRAPHICS.txt`) and the emojibase-data 17.0.0 labels and tags (MIT) for entity icons; both are data, regenerated by `apps/web/scripts/vendor-emoji.mjs` from the pinned release tarballs.

CI license check on dependencies (`pnpm licenses list` + a Mix task reading Hex metadata): allowlist = licenses compatible with AGPL-3.0 (MIT, BSD, ISC, Apache-2.0, MPL-2.0, LGPL-2.1+/3.0, GPL-3.0, AGPL-3.0, CC0/CC BY for data). Fails on GPL-2.0-only, SSPL, BUSL, other source-available or proprietary licenses, and unknown licenses.

Open questions (§9 overall)
- SDKs and other code embedded in the customer's apps (`packages/sdk-*`, `wire`, `script-types`, `api-client`, `cli`): R-6 says AGPL-3.0 for Ket. If the SDKs are AGPL too, every app that bundles one (browser JS, Android app) becomes a combined work and must be offered under AGPL to its users. Plan default until answered: the whole repo is AGPL-3.0 per R-6; recommendation: license the embeddable packages MIT so shipping an app is not affected. Owner to confirm.

Answered (§9)
- License: AGPL-3.0 (R-6, OD-01); `anubis_mcp` (LGPL-3.0) is usable.
- Billing provider, hard-quota policy, billable meters: moot, no hosted offering (R-1, OD-81, OD-82).
- SSO/SCIM paid-only vs free: moot; no editions, every feature is in the AGPL build.

Risks (§9 overall)
- SAML is security-critical XML signature code; if `ex_saml` is not actively maintained, the broker fallback is the safe path.
- Chaos and upgrade suites on kind add CI cost/time; they run nightly, not per PR.
- AGPL §13 compliance for modified installs relies on the owner setting `KET_SOURCE_URL`; Ket cannot detect a modified build. Mitigation: `bin/ket doctor` warns when the running build's git SHA is not an upstream tag and `KET_SOURCE_URL` is still the default.

---

## 10. Consolidated perf budget table (this file)

All rows tighten or add to 01 §11.1; none loosen it. Server-side rows are on the reference hardware 4 vCPU / 8 GB / NVMe (OD-39); rows marked **[est.]** were re-based from the old 8 vCPU / 16 GB reference and are confirmed or corrected by the first benchmark run on the reference box. Browser rows measure the client and did not change.

| Id | Path | Budget | Design lever | Bench id |
|---|---|---|---|---|
| UP1–UP4 | SPA bundle (shell / route / lazy / initial total) | 160 / 70 (95 insights) / lazy libs (ECharts ≤ 180, markdown ≤ 40; editor chunk alone ≤ 2.3 MB gz, UP3-editor) / ≤ 250 kB gz | route code-split, lazy heavy deps, uPlot over ECharts | `apps/web/scripts/check-bundle-budgets.ts`, Lighthouse CI |
| UP5–UP6 | LCP / TTI / TBT (desktop preset) | 2.5 s cold Fast 4G, 1.2 s cached; TTI ≤ 3 s; TBT ≤ 200 ms | static shell, `/me` preload, precompressed assets | Lighthouse CI |
| UP7–UP8 | Route change | cached ≤ 100 ms p75; skeleton ≤ 150 ms | loaders + `ensureQueryData` | Playwright traces |
| UP9 | Chart render | 10×2k ≤ 16 ms; 100k ≤ 50 ms; zoom ≤ 16.7 ms/frame | uPlot canvas, columnar data | `apps/web/bench/charts.spec.ts` |
| UP10 | Server downsample of 1M points | ≤ 250 ms added p99 **[est.]** | CH `lttb` + bucketed aggregation | `server/bench/query_lttb.exs` |
| UP11 | Grid 100k rows | ≤ 16.7 ms/frame; ≤ 60 DOM rows; ≤ 150 MB heap | TanStack Virtual | `apps/web/bench/grid.spec.ts` |
| UP12 | Live tail 1k rows/s | ≤ 15 % main thread; tail end-to-end p50 200 ms / p99 1 s (01 P22); ≤ 20 subscribers/env/node **[est.]** | server filter + sample + 100 ms batches, rAF render | `apps/web/bench/tail.spec.ts`, `e2e/tail` |
| UP13 | Monaco open / diagnostics | cold ≤ 1.5 s, warm ≤ 200 ms; ≤ 500 ms diagnostics | lazy chunk, cached types overlay | `apps/web/bench/editor.spec.ts` |
| UP14 | SPA memory | ≤ 300 MB heap after 1 h | ring buffers, `gcTime` | weekly SPA soak |
| UP15 | Bootstrap API | p99 ≤ 15 ms | ETS session cache | `k6/api_bootstrap` |
| AP2 | OpenAPI doc | p99 ≤ 5 ms | `persistent_term` binary | `k6/api_openapi` |
| AP3 | Batch API | p99 ≤ 150 ms / 50 reads | per-op execution, no tx spanning | `k6/api_batch` |
| AP1 | REST CRUD | p99 50 ms at ~1k req/s **[est.]** (01 P18 re-based) | ETS sessions, small tx | `k6/api_crud` |
| AP4–AP5 | Webhooks | enqueue→attempt p99 2 s; ~1k/s/node **[est.]**; sign ≤ 20 µs | Oban `webhooks` queue, Finch pools | `e2e/webhook_latency`, `k6/webhook_fanout`, `bench/webhook_sign.exs` |
| DP1–DP2 | Docs | `docs:gen` + checks ≤ 3 min in CI; raw `.md` / `llms.txt` p99 ≤ 5 ms | committed generated markdown, `persistent_term` | CI timing, `k6/docs_raw` |
| SH1 | Share-link view (cached insight) | 01 P17 (p99 20 ms) + rate limits §2.14 | cached-insight path, stored queries only | `k6/share_view` |
| OP3 | Telemetry overhead on ingest | ≤ 2 % micro-bench delta | Peep histograms, no labels with env/user/key ids | `bench/telemetry_overhead.exs` |
| OP4 | Single-node upgrade downtime | p95 ≤ 60 s | boot migrate, WAL replay | `e2e/upgrade_single` |
| OP5 | Rolling upgrade | < 0.1 % 5xx, all retried OK | drain order, N/N-1 skew | `e2e/upgrade_rolling` (kind) |
| OP6 | Restore drill | RTO ≤ 30 min for fixture set (50 GB CH, 1 GB app DB) from local disk (NVMe-bound; re-checked on the reference box) | native CH backup, VACUUM INTO / Litestream | `backup-drill` weekly |
| OP7 | Deprovision (SCIM/SSO) | p99 ≤ 1 s to revoke everywhere | key revocation broadcast | `e2e/deprovision` |
| OP8 | Backup impact | ingest p99 stays ≤ 10 ms during CH backup | backup bandwidth throttle | nightly k6 overlapping backup window |

CI wiring: micro (Benchee) and browser benches compare to the `main` baseline (> 10 % median regression fails, 01 §11.3); absolute thresholds above are enforced in k6 `thresholds`, Lighthouse CI `assertions`, and bench scripts' exit codes.

---

## 11. Cross-dependencies

### 11.1 Interfaces this file needs from other subsystems

| From | Interface needed |
|---|---|
| Ops registry (01 §9.3) | Every Op exposes `operationId` = op name, examples, error codes, `x-ket-*` extensions; flag `sensitive: true` for sudo-mode Ops; `GET /api/v1/ops` (name, permission, scope, confirm, dry_run) for UI gating and command palette; `POST /api/v1/batch`; every capability of the dashboard and scripts registered as an Op callable with API credentials (R-3), checked by `Ket.Ops.ParityTest`; `socket_tokens.create`. |
| `Ket.Accounts` / `Ket.Authz` | `/api/v1/auth/*` endpoints (login, logout, magic link, OAuth, passkeys v1, re-auth), `GET /api/v1/me` (member, memberships, effective permission sets per project/env, `csrf_token`, `socket_token`), `GET /api/v1/instance` (public), session list/revoke Ops, `403 reauth_required`, `403 sso_required`, device-code flow for CLI. |
| Query plan | `POST /api/v1/environments/:env_id/query` with `resolution {width_px, max_points}`, columnar JSON response (§2.2), `query_id` for cancel, progress on `query:<query_id>`, `lttb` for raw series, schema endpoint for SQL completion; executing a stored insight/dashboard definition by id with `locked_filters` for share links (§2.14). |
| Ingest / Events | publish sampled rows (≤ 5k/s/env/node, ≤ 2 kB/row) to PubSub `tail:<env_id>:<stream>` after WAL append. |
| Scripting plan | `@ket/script-types` with TSDoc on every member, single bundled `index.d.ts`; `hooks.json` (id, sync or `.background` variant (R-5), class, deadline default/max, ctx type name, allowed bridge ops, example); per-project type overlay generator (`script-types` endpoint, keyed by `config_version`); `scripts.validate`, `scripts.test` (streams to `job:<id>`), `scripts.deploy` progress on `deploy:<env_id>`; `compatibilityDate` semantics; `traceparent` passthrough in `/invoke`; `.d.ts` of pinned esm.sh imports in the `script-types` response (OD-76). |
| Agent / MCP plan | step stream schema on `agent:<agr_id>`; confirm Op with `confirmation_id`; dry-run diff payload for mutation tool calls; `mix ket.mcp.dump` JSON for docs; OAuth consent data for `/oauth/consent`; docs MCP (OD-71) reading the bundled markdown at `/app/docs` (§4.5); read-only agent mode for viewers (OD-73). |
| AI plan | Ops for request bodies (presigned object storage URL), routing decision trace per request, playground Op (`ai.playground_run`), an ordinary Op callable from the dashboard session or with an `sk` (R-3); per-model raw-passthrough toggle (OD-57). |
| Crash plan | stack frame + source context API for `<StackTrace>`; CLI source map upload endpoint docs. |
| Pipelines | delivery implementation conforming to §3.3 (headers, envelope, retry schedule, auto-disable, replay) for env **and org** endpoints (OD-84), event type registry `Ket.Pipelines.EventTypes` for docs. |
| Compliance | DSR Ops with progress on `job:<id>`; consent snippet generator. |
| Flags | `flags.validate_expression` Op; exposure chart query shape. |
| Ingest SDK plan | browser SDK offline buffer behavior during upgrades (§6); explicit host required, no default domain (OD-75), pointing at the single public hostname (OD-86). |
| Messaging (v1) | journey graph schema for the `@xyflow/react` canvas (node `canvas` positions, ports, custom node definitions from `journeys.node_types`), `journeys.validate` errors per node/port, `journeys.test_run` execution records, `templates.capabilities` (MJML availability, variable namespace) and `channels.providers` (R-28). |
| Accounts (keys) | `api_keys.last_deprecated_call_at`, `last_deprecated_op` columns (§3.2). |

### 11.2 Additions this file requests in `01-architecture.md`

- ID prefixes: `sso` (SSO connection), `dom` (verified domain), `tea` (team), `wdl` (webhook delivery / `webhook-id`), `shl` (share link); token kind `ket_shr_`.
- Error codes: `reauth_required`, `sso_required`, `tail_limit`. Remove `quota_exceeded` (R-1). Error `type` becomes `urn:ket:error:<code>` (no domain, OD-75).
- Permissions: `instance:admin` (instance role, outside org roles) and column `members.instance_role text NULL CHECK (instance_role IN ('admin'))`; `dashboards:share`.
- Tables: `instance_settings`, `share_links`, `sso_connections`, `verified_domains`, `teams`, `team_members`, `team_role_mappings`, `schema_migration_locks`. No billing, entitlement or usage tables (R-1).
- Audit for instance-level Ops: nullable `audit_entries.org_id` or a reserved instance org id.
- Channel topics (§2.7), joinable by members and API credentials: `env:`, `tail:`, `agent:`, `deploy:`, `job:`, `query:`, `presence:`.
- Env vars: `KET_DOCS_URL` (optional; external target for help links, default: bundled `/docs/*.md`), `KET_AUTO_MIGRATE`, `KET_SOURCE_URL` (AGPL §13 source link, default upstream repo at the running tag). `KET_EDGE_PUBLIC_URL` defaults to `KET_PUBLIC_URL` (OD-86).
- Spikes: S-UI1, S-UI2, S-UI3.

---

## 12. Global open questions and risks (this file)

Answered (owner, 2026-11-20)
1. License: AGPL-3.0 (R-6, OD-01); §9.8.
2. Dashboard: desktop only (OD-16); public links and embeds v1 (OD-15).
3. No docs domain, no cloud domain (OD-75, R-1, R-4): error `type` is a URN, webhook UA has no URL, SDKs require an explicit host.
4. CH backups: local disk default, S3 documented (OD-79).
5. Quotas, meters, billing: moot, no hosted offering (R-1, OD-81, OD-82).
6. Support window: none formal (OD-80).

Open questions
1. License of the embeddable packages (SDKs, `wire`, `script-types`, `api-client`, CLI): AGPL-3.0 per R-6, or MIT so apps that bundle an SDK are not covered (§9.8)?

Risks
1. Scope: ~120 screens, all v1 except `later` rows. Mitigation: `later` routes are not created; v1 routes land behind dashboard feature flags while in progress; desktop-only removes responsive work.
2. Unproven integrations gate the stack: TanStack Start SPA under Phoenix + strict CSP (S-UI2/S-UI3). Each has a no-rewrite fallback.
3. Generated everything (REST, docs, MCP, UI cache keys) amplifies Op naming mistakes; Op names are a public contract from day one and renames follow deprecation.
4. Re-based server numbers (**[est.]**) are estimates until the first run on the 4 vCPU reference box; budgets that fail there are corrected in this file and 01 §11, not silently loosened in CI.
5. Libraries flagged **[verify]**: `oidcc`, `ex_saml`, Peep longevity, `opentelemetry_bandit`, `react-grid-layout` on React 19, coss ui license, Litestream 0.5.x stability, `open_api_spex` 3.1 support, CH backup throttle setting name, `ecto_libsql` sandbox support.

---

## 13. Scratchpad, agent helpers and the git repo browser (R-23, 2026-11-22)

- **Scratchpad** (`/:org/:project/:env/scratchpad`, and an overlay from the command palette): Monaco with `@ket/script-types` (incl. `ScratchpadUtils`), Run / Cancel, an "allow writes" toggle (off by default; production asks for confirmation), a live log console (log, call, result and error events from 03 §22, with filters and timestamps), a JSON result viewer and a run timeline. Recent scratches are kept in the browser only (localStorage, per env). "Save as script" promotes the scratch to a script draft.
- **Open in scratchpad** on the user, event, flag, cohort, insight, crash and session pages: opens the scratchpad with the page entity as `context` and a prefilled first line such as `const u = await utils.scratchpad.user("usr_…")`.
- **As built (Milestone D, #172)**: page `/:org/:project/:env/scratchpad?kind=<user|event|flag|cohort|insight|crash|session>&id=…` (sidebar Automation → Scratchpad, permission `scripts:test`); the palette action "Open scratchpad" opens the same component as an overlay with the current page's entity (user, flag, cohort, insight, crash pages) as context. "Open in scratchpad" sits on the user, flag, cohort, insight (builder and SQL) and crash pages, and in an expanded event row (event, plus its session when it has one); there is no session page yet, so the session entry points are the event row and the crash page. The UI expects: `scripts.scratch_run` input `{env_id, source, lang, timeout_ms, context?, allow_writes?, confirm?, args?}` → `{run_id}` (a `confirmation_required` answer reopens the production confirmation); `scripts.scratch_cancel {env_id, run_id}`; `scripts.scratch_promote {env_id, source, lang, name}` → `{script: {id}}` or `{id}`, then opens `/scripts/:id`. Stream events (each may carry `t_us`, µs since the run started): `log {level, message}`, `call {op, dur_us | duration_ms, outcome, start_offset_us?}`, `result {value, truncated?}`, `error {code, message, details: {stack?}}` (terminal: @ket/api's `sse()` turns it into an error), `done {outcome: ok|error|cancelled, cpu_us, wall_us}`. Also: Mod+Enter runs, a timeout field (≤ 30 s), a JSON args field, per-kind console filters with counts, a collapsible JSON result viewer with raw/copy, and the last unsent scratch kept per env in localStorage next to the 20 recent ones.
- **Git repo browser** (the project's git page, R-18): a GitHub-style file list — directory tree with the last commit message and age per entry, breadcrumb, file view with syntax highlighting and line links, README preview, raw and download links; branch/ref switcher (`env/*`, `main`, free branches, tags, `refs/ket/deployed/<env>` marked "deployed"); commit list with per-commit diffs; blame. Uses the git Ops of #158/#159 (adding read Ops where missing).
  - As built (Milestone D, #173): route `/:org/:project/:env/git` (nav "Repository"; linked from `/settings/git`), all state in the URL (`ref`, `path`, `view` = tree/blob/blame/commits/commit, `sha`, `base`, `#L12-L20`). Added read Ops: `git_trees.last_commits` (last commit per entry along first parents, 2,000-commit scan), `git.blame` (first-parent blame, files up to 10,000 lines, 1,000-commit scan) and `git_commits.get` (a commit with unified hunks vs its first parent or `base`, optional `path`, 300 files). Highlighting is Monaco's colorizer loaded on first view (no editor instance); READMEs and `.md` files render with marked + DOMPurify with raw HTML shown as text. Raw/Download are object URLs of the `git_blobs.get` content (no separate raw HTTP route); images preview inline. An env branch ahead of its deployed marker links to a compare view (`git_commits.get` with `base` = deployed).
  - As built (Milestone F, owner request "like a GitHub repository page, editing in place"): the page has underline tabs Code / Commits / Branches (count) / Tags (count) / Compare and a Clone popover (HTTPS URL with copy, the git credential hint). Code: ref switcher (env branches with a "deployed" marker), branch and tag counts, the latest-commit bar (author initials, message, short id, age, `N commits` from `git.log count`), the file list (folders first, `..` row, last commit and age per entry), the README with relative links opening the repo page and relative images loaded through `git_blobs.get`. File view: path breadcrumb with copy, the latest commit of the file, Code/Blame (and Preview for Markdown), lines and size, Raw, Copy, Download, Edit, and a ⋯ menu (History, Copy permalink, Delete file); files over 1 MiB or 20,000 lines show Raw/Download only. Editing: `view=edit|new|upload` (Monaco from the script editor on the token theme, Edit / Preview / Changes tabs, the path is editable for renames and moves, a new file or rename onto an existing path is refused, drag-and-drop upload ≤ 5 MiB per file and 50 MiB per commit, delete file or directory). The commit dialog (message, optional description) commits directly or to a new branch (`<member>-patch-<n>`, default for protected branches and production); a direct commit to `env/<env>` says it deploys (or waits as a deploy request) and needs a confirmation in production; a new branch off an env branch is promoted (`git_branches.promote`: a deploy request when the env needs approval, then the request page opens). A 409 from a moved branch shows the new head: "Commit on top" (`rebase`) when the edited paths are untouched, else the changed paths with "Put my version on top" (parent = the new head) or "Commit to a new branch" (from what was opened), plus a link to compare. Commits: list grouped by day; a commit with unified or split diffs (`diff=`). Branches: default / environments (deployed or "N not deployed", pending request) / others, filter, create, compare, delete with an Undo toast (re-created at its id); protected and env branches have no delete. Tags: filter, create at a ref (`git_refs.update`), delete with Undo. Compare (`base`, `head`): the commits head adds (`git.log until`), the tree diff, and "Create deploy request" / "Deploy to <env>" when the base is an env branch. Server additions: `git_commits.create` `from_path` (rename/move, a directory too), `create` (the branch must not exist), conflict details `{head, conflicts}` and `rebase`; `git.log` `until` and `count` (`total`); `git_trees.last_commits` and log counts cached per commit and node (`Ket.Git.cached/2`, an LRU of 5,000); `git_branches.promote` asks for sudo on production. shortcut: folder drops in the upload view are not walked (files only).
- **Agent helpers** (track F, needs #110 and the AI proxy): an agent panel inside the scratchpad (write or edit the scratch from a prompt, run it, read its logs, iterate) and inside the script editor (built on #112: proposes diffs the user accepts, runs tests/replays before deploy). Both use the project's AI providers through Ket's own proxy and the agent permission model (07).
  - As built (Milestone F, #174): the scratchpad's right column and the script editor's side column get an **Agent** tab beside Output / Tests (`components/agent/helper.tsx`: the shared conversation, its run remembered per workspace in `ket:agent:helper:<env>:<scratch | script:<id>>`; while a page has one, ⌘J and the top-bar Agent button open it and the side panel stays closed). Every message carries a `workspace` (new field of `agent.runs_create` / `agent.messages_send`, ≤ 256 KiB): `{kind: scratch, source, lang, allow_writes, context}` or `{kind: script, script_id, slug, branch, entry, files}` (the editor buffer, unsaved edits included), given to the model as a `<workspace>` block after the message that names the loop (`Ket.Agent.Workspace`). Scratchpad: the agent runs `scripts.scratch_run` with the complete source; the page puts each source it runs into the editor ("The agent wrote this version", Restore yours) and streams that run in the console (an agent actor's scratch runs belong to its member: `Scratch.owner/1`, so the member reads them and they share the 30/min and 3-at-once limits); it reads the outcome with `scripts.scratch_stream` and its new `wait_ms` (≤ 30 s, waits for `done`) and iterates. Runs are read-only; a `scripts.scratch_run` with `allow_writes` counts as a change for the agent: a card in propose and auto (its approval is the production `confirm: true`), refused in ask and dry run; the page's Allow writes switch tells the agent whether to ask. Script editor: the agent type-checks, then proposes `script_versions.create` with the complete files; the card shows the diff against the editor buffer per file and its Approve reads "Accept into editor": approving creates the version (inert, nothing runs) and puts its files into the buffer (Save commits, Deploy ships). Tests run as `scripts.test_cases` on that version, and the 07 §5.9 guards keep `scripts.deploy` behind a passing test. Tool cards show a one-line digest (a scratch's result or error, `4 of 4 passed`, type errors). Evals: `bench/agent-evals/cases/scratchpad/iterate-from-logs` (ask mode: run, read the error, fix, run) and `scripts/editor-propose-diff` (propose mode, the member approves: reproduce, type-check, propose, test, no deploy); the runner gained `workspace` and `approve: all`. The palette overlay keeps no helper (too narrow).
  - Added (R-33, 15 §8): the SQL editor and the visual query builder get the same helper with workspace kinds `sql` and `query_builder`; the agent answers with `workspace_propose` diff cards (Accept into editor / Reject).

