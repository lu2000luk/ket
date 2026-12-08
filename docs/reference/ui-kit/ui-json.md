# `ui.json`

The manifest of a UI Kit item, `ui/<kind>/<name>/ui.json`. Required for `survey`, `consent_banner`,
`feedback_widget`, `crash_dialog` and `in_app`; optional for `component` and `survey_kit`. Emails have no
`ui.json`: their settings are front matter. Checked by `Ket.UiKit.Manifest` on every push; unknown keys are a
warning (`ui_manifest_unknown`), invalid values an error (`ui_manifest_invalid`).

```json
{
  "kind": "survey",
  "title": "Calm NPS",
  "entry": "index.tsx",
  "runtime": "preact",
  "kit": "ui/survey_kit/rounded",
  "sandbox": "shadow",
  "platforms": ["web"],
  "budget_kb": 12,
  "prefetch": "show",
  "motion": { "enter": "spring-subtle", "exit": "fade-fast" },
  "props": "static",
  "locales": { "default": "en", "rtl": ["ar", "he"] },
  "variants": { "calm": { "props": { "headline": "Quick question" } } }
}
```

| Key | Type | Default | |
|---|---|---|---|
| `kind` | string | the directory | must equal the `<kind>` directory when given |
| `title` | string ≤ 200 | — | display name |
| `description` | string | — | free text |
| `entry` | file name | first of `index.tsx`, `index.ts`, `index.jsx`, `index.js`, `index.html` | `.tsx`, `.ts`, `.jsx`, `.js` or `.html`; a code entry needs a default export |
| `runtime` | `preact` \| `react` | `preact` | `preact@11.2.0` with compat, or `react@19.3.1` ([budgets](../../guides/ui-kit/budgets.md)) |
| `kit` | `ui/survey_kit/<name>` | — | `survey` only: the template's kit, present in the same commit |
| `sandbox` | `shadow` \| `iframe` | `shadow` | mount in a shadow root or a sandboxed iframe |
| `platforms` | non-empty list of `web`, `android` | `["web"]` | where the item is served |
| `budget_kb` | integer 1..hard maximum | per kind | gzipped JS + CSS budget ([budgets](../../guides/ui-kit/budgets.md)) |
| `prefetch` | `show` \| `intent` \| `idle` \| `eager` | per kind, below | when files download |
| `motion` | `{enter, exit, step, list}` → preset name | — | [motion presets](../../guides/ui-kit/tailwind-and-motion.md) |
| `props` | `static` \| `script` | `static` | `script`: [the `ui.props` hook](../../guides/ui-kit/script-props.md) |
| `props_schema` | JSON Schema (flag-schema subset) | — | validates script props; warning when `props: "script"` lacks it |
| `locales` | `{default, rtl}` | — | default locale and right-to-left locales |
| `variants` | `{<key>: {props: {...}}}`, ≤ 20 | — | props-only variants; file variants live in `variants/<key>/` |

## `prefetch`

| Value | Downloads | Default for |
|---|---|---|
| `eager` | right after boot, only when the UI must show now (a banner with no stored decision) | `consent_banner` |
| `idle` | in `requestIdleCallback` once the UI is eligible | `in_app` |
| `intent` | on pointer enter or focus of the trigger | `feedback_widget` |
| `show` | when the trigger fires | `survey`, `crash_dialog` |

## Item files

| Path | |
|---|---|
| `strings/<locale>.json` | a flat object of strings per locale |
| `styles.css` | the Tailwind entry |
| `assets/*` | images, fonts, JSON, SVG; content-hashed |
| `variants/<key>/*` | files replacing base files in that variant |
| `fixtures/*.json` | preview props sets |

Limits: 200 files, 2 MB of sources, 4 MB of assets.

## Diagnostics

Every check reports `{file, line, col, severity, code, message}`. Codes include `ui_manifest_missing`,
`ui_manifest_invalid`, `ui_manifest_unknown`, `ui_entry_missing`, `ui_entry_no_default`, `ui_kit_missing`,
`ui_import_not_allowed`, `ui_import_outside`, `ui_over_budget`, `ui_too_many_files`, `ui_sources_too_large`,
`ui_assets_too_large`, `ui_props_schema_missing`, `consent_reject_missing`, `survey_submit_missing`,
`ui_submit_missing`, `in_app_dismiss_missing`, `ui_tool_missing`, `ui_compile_timeout`, `ui_busy` and `ui_internal`.
