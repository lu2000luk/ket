# Spikes S-UI1, S-UI2, S-UI3 (roadmap #18)

Plan: `docs/plan/08-dashboard-docs-ops.md` §2.2, §2.13 and the UP table. Versions are pinned in `apps/web/package.json`.
Owner instruction for this step: **no timing runs yet.** Correctness and size results below were run now; the timing harnesses are built, each was run once at a tiny size only to prove it runs, and those numbers were discarded. Timing picks are therefore provisional where marked.

## Picks

| Question | Pick | Evidence now | Open |
|---|---|---|---|
| S-UI1 time series | uPlot | smallest bundle (21.5 kB gz); renders all five scenarios (canvas non-blank) | the five timing bars, see "Deferred timing" |
| S-UI1 exotic charts | ECharts modular, lazy | 160.7 kB gz for line+scatter+grid+canvas (UP3 budget 180 kB gz); sankey/geo/treemap add to this and are unmeasured | UP3 with those series registered |
| S-UI1 TanStack Charts | not picked | `@tanstack/charts` 1.5.0 canvas works and costs 31.7 kB gz for line+dot only; no numbers on speed yet | timing run decides if it stays a candidate |
| Grid | TanStack Virtual over a real `<table>` with spacer rows | harness renders 100k rows with 38 DOM rows mounted (bar: <= 60) | scroll p95 and heap (UP11) deferred |
| S-UI2 SPA under Phoenix | TanStack Start SPA mode, plus a post-build step (below) | all routes deep-link, zero CSP violations, no inline script, br/gz precompressed, hashed assets immutable | none |
| S-UI2 Monaco | keep Monaco, lazy, own-origin workers | loads and spawns `ts.worker` and `editor.worker` under CSP; **2.2 MB gz exceeds the old 1.4 MB bar** (below); needs `style-src 'unsafe-inline'` | decided (owner, 2026-11-21): keep Monaco, load it only on the editor routes, own row UP3-editor ≤ 2.3 MB gz; all other budgets unchanged |
| S-UI3 coss ui + Base UI | adopt; strict CSP works for the gallery | 0 CSP violations, axe 0 violations (WCAG 2 A/AA, 2.1 A/AA) idle and with dialog, menu, popover, select, tooltip, toast open | none |

The plan fallbacks were not needed: not "ECharts everywhere", not "plain Vite + Router", not "`style-src 'unsafe-inline'` for the whole app" (only needed for Monaco, see CSP).

## S-UI2 findings (what Phoenix must do)

Emulated by `apps/web/e2e/serve.mjs` (about 50 lines; mirror these rules in the Elixir plug):

- `/assets/*`: `Cache-Control: public, max-age=31536000, immutable`; a missing asset is a real 404, never the shell.
- Precompressed `.br` / `.gz` chosen by `Accept-Encoding`, with `Vary: Accept-Encoding`. `apps/web/scripts/postbuild.mjs` writes them (107 files, brotli q11).
- Any other extensionless GET returns `_shell.html` (200, `no-cache`).
- CSP on every response: `default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' data: blob:; connect-src 'self'; worker-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'`.

Findings that changed the plan's assumptions:

1. **The Start SPA shell is not script-free.** `dist/client/_shell.html` contains three inline `<script>`s (scroll restoration, router stream bootstrap, cleanup). With `script-src 'self'` the app does not start. Fix: `postbuild.mjs` moves each into a content-hashed `/assets/boot-<hash>.js` (works because they only use `document.currentScript`). The test asserts no `<script>` without `src` remains. Fallback if Start changes the shell shape: serve hashes of the three scripts instead (`'sha256-…'` in `script-src`; still no `unsafe-inline`).
2. **Monaco needs inline styles.** Under `style-src 'self'` the editor works but raises 30 violations (3 `style-src-elem`, 27 `style-src-attr`); Monaco has no nonce support (`domStylesheets.js` never reads one). Allowing only `style-src-attr 'unsafe-inline'` still leaves the 3 element violations, and Monaco's style content is dynamic, so hashes are not stable. Pick: `style-src 'self' 'unsafe-inline'`, with scripts, workers, fonts and connections still strict. CSS injection is the residual risk (owner ruled self-host trusted, so accepted).
3. **Base UI's inline `<style>` is avoidable.** Wrapping the app in `<CSPProvider disableStyleElements>` and defining `.base-ui-disable-scrollbar` in `styles.css` removes it. With that, the gallery passes under plain `style-src 'self'` (run `CSP_STYLE="style-src 'self'" pnpm --filter web e2e`: gallery passes, Monaco test fails with the 30 violations above).
4. **React error #418 at `/` only.** The prerendered shell has an empty body but the router matches `/` as server-rendered, so hydration warns once and React recovers by rendering on the client. Same without CSP and unchanged by `defaultSsr: false`. Other routes are clean. The e2e filters this one error and the heading is asserted. Fix candidate for the real index route: redirect `/` to the first project route, so no route content renders at `/`.
5. `monaco-editor` 0.57 package exports map `./*` to `esm/vs/*.js`, so worker imports are `monaco-editor/editor/editor.worker?worker` (no `esm/vs`, no `.js`).
6. `@import "geist"` from the coss init is Next-specific and breaks the Vite build; replaced with `@fontsource-variable/geist-mono` (as 08 §2.1 intends).

Deep links checked (status 200, h1 rendered, no CSP errors): `/`, `/spike/gallery`, `/acme/web/prod/scripts/abc123` (the last mounts Monaco).

### Sizes (gzip, from `pnpm --filter web build && node apps/web/scripts/sizes.mjs`)

| Item | Value | Plan bar |
|---|---|---|
| Shell JS (what `_shell.html` loads) | 108.4 kB gz | UP1 <= 160 kB gz: pass |
| Monaco core chunk (`editor.api`) | 680.4 kB gz | |
| Other lazy Monaco JS (editor.main plus per-language chunks) | 573.1 kB gz | |
| `ts.worker` | 1449.7 kB gz | |
| `editor.worker` / `json.worker` | 90.5 / 125.2 kB gz | |
| Core + ts.worker + editor.worker | 2220.6 kB gz, 1627.4 kB brotli | UP3-editor (editor chunk only) <= 2.3 MB gz: pass (the old 1.4 MB bar is replaced) |

`ts.worker` alone is above the budget, so no import trimming can pass it; an api-only import (which also drops editor features such as find and hover) saves only about 166 kB gz in the lazy chunks. The plan marked UP3 `[verify first build]`. Verdict (owner, 2026-11-21: "only load the editor when needed, and for that and only that raise the budget"): keep Monaco; it and its workers load only on the editor routes (lazy chunk, workers fetched on first editor mount, never in the shell or other routes; prefetch at most on hover of the Scripts link); UP3 gets a separate UP3-editor row of 2.3 MB gz for that chunk only (served as brotli 1.6 MB), and every other budget is unchanged. The CodeMirror 6 fallback is not taken; the TS language service is the reason Monaco was chosen. The full `monaco-editor` import also emits unused `css.worker` and `html.worker` files (never requested), which is dead weight in the image only.

Tailwind CSS for the gallery: `styles-*.css` 129.7 kB raw (18.2 kB gz). Fonts are self-hosted woff2 (Inter, Geist Mono Variable).

## S-UI3 notes

- coss ui installed with `pnpm dlx shadcn@latest init @coss/style -t start -b base` in `apps/web` (the plan says `packages/ui`; move at roadmap #98). The init copies the whole style (about 60 components) and adds `components.json`; unused components were deleted, 25 kept plus `segmented-control` (a dependency of `tabs`). Re-add others with `shadcn add @coss/<name>`. Vendored files are excluded from Biome (`biome.json`), like a lockfile.
- Two a11y defects in coss defaults, fixed in our copy: inactive `TabsTab` text (`text-muted-foreground/72` on `bg-muted`) is 2.96:1 against the 4.5:1 requirement, now `text-muted-foreground`; the solid `destructive` Button was flagged by axe as well and the gallery uses `destructive-outline` (axe node list in the first run pointed at it; the solid variant's contrast was not re-measured separately). `Slider` needs `getAriaLabel` on the thumb, since `aria-label` on the root leaves the range input unlabeled.
- `pnpm dlx shadcn init` rejects the project until Tailwind CSS and a `@/*` path alias exist; both were added (`src/styles.css`, `tsconfig.json` paths, `resolve.tsconfigPaths` in `vite.config.ts`).
- TanStack Table: the registry now serves v9.3.1, while 08 U6 says v8. Not installed here; the grid harness uses Virtual only. Decide v8 vs v9 at the DataGrid step.

## Deferred timing (run on the reference runner, nothing here was timed)

Commands (from the repo root; `BENCH_CPU=4` applies the 4x "mid-tier" profile, `BENCH_SMOKE=1` is the one-iteration proof-of-run):

| Command | Checks | Bars |
|---|---|---|
| `pnpm --filter web bench:charts` | uPlot vs ECharts vs TanStack Charts canvas, 5 repeats, median | 10 series x 2k first render <= 16 ms; 100k first render <= 50 ms; 100k zoom p95 per-step <= 16.7 ms; 20k scatter <= 100 ms; 24 x 500 small multiples <= 60 ms total (UP9) |
| `pnpm --filter web bench:sizes` | gz per lib chunk (`lib-uplot`, `lib-echarts`, `lib-tanstack`) | JS gz added <= 60 kB; UP3 ECharts <= 180 kB |
| `pnpm --filter web bench:grid` | 100k-row virtualized table scroll, DOM rows, heap | p95 frame <= 16.7 ms, <= 60 rows, heap <= 150 MB (UP11) |
| `pnpm --filter web build && pnpm --filter web bench:route` | route change (20 navigations) and cold-load TBT/LCP probe | route p75 <= 100 ms (UP7); TBT <= 200 ms (UP6 stand-in; Lighthouse CI TTI is a later step) |
| `pnpm --filter web bench` | all of the above in sequence | |

Harness caveats: `charts.ts` times create-plus-first-paint with a 1-pixel canvas readback to force the deferred canvas work, and zoom is a per-step `setScale`/`setOption`/`update` with the same readback (the "drag-zoom frame time" proxy, not a real pointer drag); libs are dynamically imported once before timing. The bench runs in Chrome stable via `channel: "chrome"`. The smoke runs only proved every lib renders every scenario; no conclusions are drawn from their numbers.

## Correctness commands (run now, all green)

- `pnpm --filter web build` then `pnpm --filter web e2e`: 6 tests (3 deep links, shell/asset rules, Monaco under CSP, gallery CSP + axe).
- Dev servers only used ports 19401 (bench) and 19402 (SPA stand-in).

## Cleanup when the real dashboard lands

The routes `src/routes/spike.gallery.tsx`, `src/routes/$org.$project.$env.scripts.$scriptId.tsx` and `src/spike/` are spike fixtures; delete them (and the `/` link to the gallery) once real routes exist. Keep `scripts/postbuild.mjs`, `e2e/serve.mjs` as the reference for the Phoenix plug, and `bench/` as the regression bench (UP9 asks for it).
