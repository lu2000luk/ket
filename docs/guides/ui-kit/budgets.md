# Size budgets

A custom UI ships to your users' devices, so each item has a budget: gzipped JS + CSS of the item, without the
shared runtime. Assets are counted and listed but load only when the UI references them.

| Kind | Default | Hard maximum |
|---|---|---|
| `survey` | 12 KB | 40 KB |
| `survey_kit` (all inputs) | 8 KB | 24 KB |
| `consent_banner` | 6 KB | 16 KB |
| `feedback_widget` | 12 KB | 40 KB |
| `crash_dialog` | 8 KB | 24 KB |
| `in_app` | 10 KB | 40 KB |
| `component` | counted in each importer | — |

- Over budget is `ui_over_budget`: a warning in ui_kit.compile and on a free branch, an **error** on an env-branch
  push, so it cannot deploy.
- Raise it explicitly with `ui.json` `"budget_kb": 20`, up to the hard maximum.
- The compile reports sizes per item and per module (from the esbuild metafile) in `ui_versions.output` and in
  ui_kit.compile's answer.

## Shared runtimes

Runtimes are not part of an item's budget. They are separate content-addressed chunks, downloaded once per page and
shared by every custom UI on it, and cached by the browser across versions:

| Chunk | Budget (gzip) | Holds |
|---|---|---|
| UI loader (`@ket/js`, lazy) | 2 KB | descriptors, preloading, fallback |
| Kit runtime (lazy, shared) | 4 KB | mounting, look tokens, the HTML binder, motion presets, focus trap |
| Preact runtime (lazy, shared) | 6 KB | Preact 11.2.0 with hooks, compat and jsx-runtime, `motion` |
| React runtime (lazy, opt-in) | 62 KB | React 19.3.1 and `react-dom/client`, `motion/react` |

The default `"runtime": "preact"` keeps a custom survey at roughly 15 to 20 KB on a page. `"runtime": "react"` is the
explicit opt-in for libraries that need React internals; a `react` item always renders with its own React, also in a
React app. The SDK core never contains a UI or a UI framework: a page with no custom UI shown downloads none of this.

The budget lines are checked in CI by `scripts/ci/sdk-size.mjs`.
