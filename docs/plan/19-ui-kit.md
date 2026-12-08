# 19 — UI Kit: custom UIs from HTML or React, stored in git, compiled on the server, loaded lazily

Status: v1 plan · 2026-12-01. Owner ruling R-38 (10-decisions Part 2). Roadmap **Milestone G** (09, #373–#383). This file is binding for custom end-user UIs (surveys with templates and an input kit, the consent banner, the feedback widget, the crash report dialog, in-app messages and React email templates), their sources in the project repo, the server compiler, the lazy delivery contract of the SDKs, the `ui_kit` agent workspace and the UI Kit dashboard area. Where it disagrees with 06 §3.5–§3.6 and §5.3 (built-in widgets, banner and their look), 02 §14.4 (SDK size budgets) or 08 (page map), this file wins; those sections point here.

**Merge order.** This plan builds on `plan/g` (R-28/R-29: #211 templates with repo sources, #214 in-app messages and the `@ket/js/in-app` renderer, #216 marketing pages), which is **not merged** when this file is written. `plan/g` merges into master first; this file references its rows by number and its sections as "05 §11.x (plan/g)". When `plan/g` lands, its G intro line in 09 and the R-38 line added here are joined into one.

Owner request (2026-12-01, verbatim): "And for all the generated UIs (surveys, cookie banner, feedback etc) allow users to make their own from HTML snippets and generate them with the agent and store them in the git repo, for surveys allow making a template file and then a kit of inputs etc. put all the UI stuff in a new page called UI Kit which has lots of creative features to make these UIs feel as good as possible. and to all these things add react support (to emails templating too) with compile buttons etc. and for custom UIs etc allow making the UI files have access to things like tailwind, motion.dev etc but try compiling on the server and most importantly download the UIs and their extra files only when needed to clients."

Name: "UI Kit" here is the customer-facing UI area. It is unrelated to 08 §0 U4 (coss ui, the dashboard's own component kit).

Planned names (Ops, the ui.props hook family, the `@ket/ui-kit` API) are written without code spans where a check would read them as built, or in `ts nocheck` blocks (§17).

## 1. Goals and non-goals

Goals

- **U1 Own UIs for every generated UI.** Surveys, the consent banner, the feedback widget, the crash report dialog, in-app messages and emails can each be replaced per env by a UI written as an HTML snippet or in React (TSX), with Ket's built-in UI as the fallback.
- **U2 In git.** UI sources are files in the project repo (03 §21), versioned, branched, reviewed and pinned per env by its deploy like scripts and repo templates.
- **U3 Compiled on the server.** esbuild, the Tailwind v4 compiler and React Email run on the Ket server; nothing is fetched from a CDN at compile time or at runtime.
- **U4 Lazy.** The SDK core never contains a UI or a UI framework; a UI's code, styles and assets download only when that UI is about to show, once, and are cached forever by content hash.
- **U5 Feels great.** The UI Kit page gives starters, live preview with device frames and themes, motion presets, an accessibility checker, locales, A/B variants, history, preview on the customer's own site, size budgets and an agent that writes and checks UIs.

Non-goals

- No arbitrary npm at runtime or compile time: libraries come from a pinned, vendored allow-list (§5).
- No server-side rendering of web UIs for end users (emails are rendered on the server; web UIs render in the browser).
- No new trust boundary: UI authors are trusted members (R-1); the protections are for end users (no data of other users in props, sanitized bindings, CSP and SRI support on the customer's site).
- No native (Kotlin/Swift) rendering of custom UIs in v1 (§7.7).
- Web scripts (R-43, 24 Part C) are not a UI Kit kind: free-form JS/TS that runs on matching pages, with its own model, editor and loader. They reuse this file's compiler steps (a `web_script` profile of `Ket.UiKit.Compile`, §6.1) and `/u/v1/` delivery with SRI and nonce support (§7.2–§7.3).

## 2. What exists today

| Piece | Where | Used here for |
|---|---|---|
| `@ket/ui`: feedback widget, `@ket/ui/survey` renderer, `<ket-consent-banner>`, framework-free Shadow DOM, `look.ts` (`derive` from accent, background, contrast in OKLCH with WCAG minimums) | `packages/ui`, 06 §3.5, §3.6, §5.3 | the built-in UIs stay the fallback; `derive`, the focus trap and the strings model move into the kit runtime (§7.3) |
| Widget studio: per-env `look` in `feedback_settings` (`Ket.Feedback.Look`), live preview, icon picker, "Get code" | `/settings/widgets`, `apps/web/src/components/widgets/*`, #298 | its controls are reused in the UI Kit preview (§13.3) |
| Lazy SDK chunks and gzip budgets (core 16 KB, surveys 10 KB, feedback widget 14 KB, consent banner 8 KB, …) | `scripts/ci/sdk-size.mjs`, 02 §14.4 | new lines for the UI loader and runtimes (§7.6) |
| Survey editor with a live preview of the real renderer, question types, logic rules | `apps/web/src/components/feedback/survey-editor.tsx`, merge 08addf76 | template and kit pickers, custom input types (§9) |
| esbuild 0.28.2 binary and the TS 7 native tsc in the server image, script builds under MuonTrap with a 10 s timeout | `deploy/docker/Dockerfile`, `Ket.Scripts.Build` (03 §9.2) | the UI compiler reuses both (§6) |
| workerd sandbox pool | 03 §3 | React Email rendering and HTML → module transforms run there, never on the BEAM (§6.4) |
| Templates: Liquid + MJML, repo sources under `templates/**` pinned at `refs/ket/deployed/<env>`, push validation, preview, test send (#211); in-app messages and `@ket/js/in-app` with the shared survey renderer (#214); marketing pages (#216) | 05 §11.5–§11.6 (plan/g) | React email templates are a fourth template format (§10); custom in-app UIs plug into #214's renderer slot (§8.5) |
| Agent workspaces `scratch`, `script`, `sql`, `query_builder` with `workspace_propose` diff cards | `Ket.Agent.Workspace`, 08 §2.9 | new kind `ui_kit` (§12) |

## 3. UI kinds and their contracts

A **UI item** is one directory in the repo that compiles to one browser module (or, for emails, one HTML template). Each kind has a fixed contract: what the UI receives, what it may call, and the built-in UI that shows when the custom one cannot.

| Kind | Replaces | Props (in) | Actions (out) | Fallback |
|---|---|---|---|---|
| `survey` | the survey renderer (06 §3.5) | the served survey (questions, logic, sentiment options), the current step, answers so far | `answer(id, value)`, `next()`, `back()`, `submit()`, `dismiss()` | `@ket/ui/survey` |
| `survey_kit` | the input components of a survey | per input: `KitInputProps` (§9.2) | `onChange(value)`, `onCommit()` | the built-in kit |
| `consent_banner` | `<ket-consent-banner>` (06 §5.3) | purposes with their state, regions, links (privacy policy), the banner config | `grantAll()`, `denyAll()`, `save(purposes)`, `openPreferences()` | `<ket-consent-banner>` (always shown when the custom one fails: consent must be askable) |
| `feedback_widget` | the feedback widget (06 §3) | feedback config (kinds, sentiment options, email field, screenshots), trigger look | `submit({kind, text, sentiment, email?, screenshot?})`, `captureScreenshot({mask})`, `close()` | `@ket/ui/feedback` |
| `crash_dialog` | the crash report dialog (06 §3) | the crash id, the error summary the SDK holds | `submit({text, email?})`, `close()` | the built-in dialog |
| `in_app` | an in-app message layout (05 §11.6, plan/g) | the message content (title, body, image, buttons, custom JSON), the message kind | `click(buttonIndex)`, `dismiss()`, `track(name, props)` | #214's renderer |
| `component` | — | its own props | — | — (imported by other items, never shown alone) |
| `email` | an email template body (05 §11.5, plan/g) | the §11.5.2 template variables | — | — (a failed compile blocks the push, as Liquid/MJML do) |

Every web kind also receives `look` (the derived tokens of the env's look, §13.3), `strings` (the chosen locale's strings), `env` (`locale`, `dir`, `scheme`, `reducedMotion`, `device`: `mobile` / `tablet` / `desktop`, `platform`: `web` / `android`) and `ket` (the action bridge, §7.3). Actions are the only way out: a UI never calls Ket endpoints itself, so validation, consent rules and rate limits stay in the SDK and the server.

**As built (Milestone G, #377): the kinds wired to the SDK paths.**
- `consent_banner` (#375): `grantAll`, `denyAll`, `save`, `openPreferences` and `dismiss` go to `ket.consent`. Its fallback is `<ket-consent-banner>`.
- `feedback_widget`: `ket.feedback.open()` shows the bound widget, and with `options.ui` the floating trigger of the built-in widget opens it too (`WidgetOptions.onTrigger`); hovering the trigger prefetches it (`intent`).
  - props: `config` (from `GET /i/v1/feedback/config`), `kind`, `sentiment`, `message`, `email`, `title` and `subtitle` of the open call.
  - `submit({kind, text, sentiment, email, screenshot})` sends through `ket.feedback.send`, the same envelope endpoint the built-in widget uses, with the call's links and metadata and source `widget`.
  - `captureScreenshot({mask})` uses `@ket/ui`'s redacting capture, which now also leaves out `[data-ket-ui]` hosts and frames.
  - `close` and `dismiss` close the widget. A failed `submit` keeps it open.
- `crash_dialog`: `ket.showReportDialog()` (and the automatic dialog after an unhandled crash) shows it with `crashId` and `summary` (`Type: message` of the last crash). `submit({text, email})` sends kind `bug`, source `crash_dialog` and the crash link.
- `in_app`: #214's renderer looks up `in_app:<message key>`, then `in_app`.
  - props: `message` (`id`, `key`, `kind`, `content`, `variant`).
  - `click(i)` runs button `i`'s action (url, event, dismiss) with `$message_clicked` exactly as the built-in buttons do, `dismiss()` sends `$message_dismissed`, and `track(name, props)` adds `$message_key`.
  - `$message_shown` is sent when the custom or the built-in UI shows. An eligible message prefetches its UI in `idle` mode. Kinds `survey` and `custom` are unchanged.
- Fallbacks: each kind's built-in UI shows when no UI is bound, when `options.ui` is off, and when a load fails (`$ui_failed`).

```ts nocheck planned @ket/ui-kit API (R-38): lands in packages/ui-kit with #374/#375
import type { ComponentType } from "preact";
interface UiEnv { locale: string; dir: "ltr" | "rtl"; scheme: "light" | "dark"; reducedMotion: boolean; device: "mobile" | "tablet" | "desktop"; platform: "web" | "android" }
interface UiBase<S extends Record<string, string> = Record<string, string>> { look: LookTokens; strings: S; env: UiEnv; ket: { track(name: string, props?: Record<string, unknown>): void } }
interface SurveyUiProps extends UiBase { survey: ServedSurvey; step: number; answers: Record<string, unknown>; kit: SurveyKit;
  actions: { answer(id: string, value: unknown): void; next(): void; back(): void; submit(): Promise<void>; dismiss(): void } }
interface ConsentUiProps extends UiBase { purposes: ReadonlyArray<{ key: string; label: string; required: boolean; granted: boolean | null }>; links: { policy?: string };
  actions: { grantAll(): Promise<void>; denyAll(): Promise<void>; save(granted: string[]): Promise<void> } }
interface FeedbackUiProps extends UiBase { config: FeedbackConfig;
  actions: { submit(item: { kind: string; text: string; sentiment?: string; email?: string; screenshot?: Blob }): Promise<void>; captureScreenshot(opts?: { mask?: string }): Promise<Blob>; close(): void } }
interface CrashDialogUiProps extends UiBase { crashId: string; summary: string; actions: { submit(r: { text: string; email?: string }): Promise<void>; close(): void } }
interface InAppUiProps extends UiBase { message: ServedMessage; actions: { click(i: number): void; dismiss(): void } }
type UiModule<P> = { default: ComponentType<P>; meta?: { motion?: MotionPreset } };
```

## 4. Sources in the project repo

### 4.1 Layout

```
ui/<kind>/<name>/ui.json            # manifest (below)
ui/<kind>/<name>/index.tsx          # React/TSX entry   — or —   index.html (HTML snippet entry)
ui/<kind>/<name>/styles.css         # optional; Tailwind entry (`@import "tailwindcss";`, @theme, @utility)
ui/<kind>/<name>/strings/<locale>.json
ui/<kind>/<name>/assets/*           # images, fonts, Lottie/JSON, SVG; content-hashed on compile
ui/<kind>/<name>/variants/<key>/*   # files that replace base files in variant <key> (§11)
ui/<kind>/<name>/fixtures/*.json    # preview props sets ("states": first question, thank-you, error…)
ui/survey_kit/<kit>/kit.json        # question type → input component (§9)
ui/survey_kit/<kit>/inputs/<type>.tsx
ui/component/<name>/…               # shared parts, imported as "@ui/<name>"
templates/<key>/email.tsx           # React email template (§10), beside #211's .mjml/.html/.txt
```

`ui.json`:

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
  "locales": { "default": "en", "rtl": ["ar", "he"] }
}
```

`runtime`: `preact` (default) or `react` (§7.4). `sandbox`: `shadow` (default) or `iframe`. `platforms`: `web`, `android` (§7.7). `budget_kb`: the gzipped JS + CSS budget of this item without the shared runtime (default per kind, §6.6). `prefetch`: `show`, `intent`, `idle`, `eager` (§7.2). `props`: `static` or `script` (§8).

### 4.2 Versions and deploys

- Ket interprets `ui/**` and `templates/**/email.tsx` on every ref update (03 §21.4 step 2), like #211 does for `templates/**`: changed items are compiled (§6); a failure fails the push (`ng <ref> ui invalid: ui/survey/calm-nps/index.tsx:12: <first error>`). A valid compile becomes a `ui_versions` row (`uiv_…`) keyed by `(item, tree_sha of the item directory and its imported components and kit)`, so identical trees across branches and envs share one compile.
- The env runs what `refs/ket/deployed/<env>` contains: a push to `env/staging` changes staging's UIs, production keeps its commit until its own deploy (and its deploy request, when required). Deliveries and responses record the UI version they were shown with.
- The dashboard edits UI files through commits on a branch, as the script editor does (03 §21): "Save" commits to the branch being edited, "Deploy" moves the env branch (or opens a deploy request in protected envs). There is no stored (non-git) UI source: the owner asked for git.
- A UI is **used** in an env through a binding (§11.1): which item serves which kind (and which surveys or messages), with optional variants. Bindings are env settings, changed through Ops, audited.

### 4.3 Data model (app DB)

```sql
CREATE TABLE ui_items (            -- one per repo directory ui/<kind>/<name>, per project
  id            text PRIMARY KEY,  -- uik_…
  project_id    text NOT NULL,
  kind          text NOT NULL,     -- survey | survey_kit | consent_banner | feedback_widget | crash_dialog | in_app | component | email
  path          text NOT NULL,     -- ui/survey/calm-nps, templates/welcome/email.tsx
  title         text,
  created_at    timestamptz NOT NULL, updated_at timestamptz NOT NULL,
  UNIQUE (project_id, path)
);
CREATE TABLE ui_versions (
  id            text PRIMARY KEY,  -- uiv_…
  item_id       text NOT NULL REFERENCES ui_items,
  tree_sha      text NOT NULL,
  commit_sha    text NOT NULL,     -- first commit seen with this tree
  status        text NOT NULL,     -- ready | failed
  runtime       text,              -- preact@11.2.0 | react@19.3.1 | null (email)
  output        jsonb NOT NULL,    -- {entry, css, assets: [{path, hash, bytes}], integrity: {file: sha384}, sizes: {js_gz, css_gz, assets}, variants: {key: {...}}, locales: [...]}
  diagnostics   jsonb NOT NULL DEFAULT '[]',
  created_at    timestamptz NOT NULL,
  UNIQUE (item_id, tree_sha)
);
CREATE TABLE ui_env_versions (     -- what each env runs, moved by its deploy
  env_id text NOT NULL, item_id text NOT NULL, version_id text NOT NULL, PRIMARY KEY (env_id, item_id)
);
CREATE TABLE ui_bindings (         -- §11.1
  env_id text NOT NULL, slot text NOT NULL,   -- kind, or kind:<srv_…|iam key> for one survey or message
  item_id text NOT NULL, variants jsonb,      -- {experiment | flag, map: {variant → variant key}}
  updated_by text, updated_at timestamptz NOT NULL, PRIMARY KEY (env_id, slot)
);
CREATE TABLE ui_preview_links (    -- §13.6
  id text PRIMARY KEY,             -- uip_…
  env_id text NOT NULL, version_id text NOT NULL, variant text, created_by text NOT NULL, expires_at timestamptz NOT NULL
);
```

Compiled files live in `Ket.Storage` under `ui/<project>/<sha256>.<ext>` (content-addressed; shared across versions).

**As built (Milestone G, #373).** `Ket.UiKit` (Boundary context) with `Ket.UiKit.Source` and `Ket.UiKit.Manifest`; migration `20261231220373_create_ui_kit` (`ui_preview_links` is left to #375 with its Ops).
- Push validation runs on **every** branch push and dashboard/API commit (a `Ket.Scripts.GitDeploy` tree check; GitDeploy now also calls tree checks for free branches with `env = nil`, which #211's repo templates skip): unknown kind directories under `ui/`, item names that are not slugs, and the first error of the first broken item (sorted by path) refuse the ref update as `ui invalid: <file>:<line>: <message>`. Until #374's compiler, the check is `Ket.UiKit.Manifest`: `ui.json` fields (unknown keys warn), the entry and its default export, `kit.json` inputs and custom types, JSON files, strings per locale (missing keys warn), the §6.1 step 2 HTML refusals, the §5 import allow-list (`motion/react` needs runtime react), `@ui/<name>` components present in the commit, relative imports staying inside the item, and the 200 files / 2 MB / 4 MB limits; `budget_kb` is checked against the §6.6 hard maximum. `ui.json` is optional for `component` and `survey_kit` items (a kit needs `kit.json`). Emails accept `react`, `react-email`, `@react-email/render` and `@ket/ui-kit` imports and an optional `render:` front matter.
- `ui_versions.tree_sha` is the item tree id, or (when the item imports components or names a kit, transitively) a sha1 over it and those trees; `status` is `ready` (failed trees never persist: the push is refused); `output` holds the manifest with its defaults (runtime, sandbox, platforms, prefetch per kind, props, budget), entry, files `{path, sha, bytes}`, imports, kit, kit types, locales, variants (directories and `ui.json` props-only ones), fixtures, sizes and `compiled: false` until #374; warnings are `diagnostics`. `ui_env_versions` also stores the deployed `commit_sha`; it is rewritten by a GitDeploy deploy hook each time `refs/ket/deployed/<env>` moves.
- Protected envs: a GitDeploy deploy gate turns an env-branch push that changes UI items into a deploy request when the env's `require_approval` lists `ui:deploy` or `scripts:deploy`, or the pusher lacks `ui:deploy`; approving it moves the deployed commit and the env versions. `environments.protection_update` accepts `ui:deploy`, which also gates ui_kit.bind/unbind (`approval: true`).
- Slots also include `survey_kit` and `survey_kit:<srv_…>` (env default and per-survey kit); `survey:<id or key>` is stored with the `srv_` id. Variants map `{experiment | flag, map}` is checked against the flag's variants and the env's deployed item variants. Developers get `ui:read`/`ui:write` but not `ui:deploy` (project_admin and above).
- Ops built: ui_kit.list, ui_kit.get, ui_kit.files, ui_kit.history, ui_kit.diff (revisions or `uiv_` versions), ui_kit.create (kind scaffolds in TSX or HTML following §3), ui_kit.update_files, ui_kit.duplicate, ui_kit.delete (refused while bound), ui_kit.bind, ui_kit.unbind, ui_kit.bindings, ui_kit.stats (KetQL over `$ui_shown`, `$ui_action`, `$ui_dismissed`, `$ui_failed` with `$ui_id`, `$ui_version`, `$ui_variant`, `$ui_reason`, `$ui_load_ms`); writes commit through git_commits.create.

## 5. Libraries: a pinned, vendored allow-list

UIs ship to end users, so their dependencies are a fixed list built into the Ket image, reviewable, with no runtime CDN and no npm at compile time. Versions were checked on the npm registry on 2026-12-01.

| Package | Version | Licence | Use |
|---|---|---|---|
| `preact` (+ `preact/hooks`, `preact/compat`, `preact/jsx-runtime`) | 11.2.0 | MIT | default runtime (§7.4); `react` / `react-dom` imports alias to `preact/compat` |
| `react`, `react-dom` | 19.3.1 | MIT | opt-in runtime `react` (the same version as `apps/web`) |
| `motion` | 14.14.0 | MIT | animations: `motion/mini` and `animate` on any runtime; `motion/react` only with runtime `react` |
| `tailwindcss` (standalone CLI binary `tailwindcss-linux-x64` / `-arm64`, glibc and musl, from the v4.3.5 GitHub release, sha256-checked at image build like esbuild) | 4.3.5 | MIT | utility CSS compiled per item (§6.3); the same version as `apps/web` |
| `lucide-react` | 1.77.0 | ISC | icons, tree-shaken (the version `apps/web` pins) |
| `clsx` | 2.1.1 | MIT | class names |
| `react-email` (components: `Html`, `Body`, `Button`, `Tailwind`, `Markdown`, …) | 6.11.14 | MIT | email templates (§10); `@react-email/components` is deprecated on npm, its components now ship in `react-email` |
| `@react-email/render` | 2.3.1 | MIT | renders a React email to HTML and plain text on the sandbox pool |
| `axe-core` | 4.14.1 | MPL-2.0 (file-level copyleft; shipped unmodified as its own file, compatible with AGPL-3.0) | the accessibility checker in the dashboard preview (§13.4); not shipped to end users |
| `@ket/ui-kit` | the Ket version | AGPL-3.0 (with the SDK's linking terms) | kit runtime: mount, look tokens, strings, focus trap, motion presets, the action bridge, the default survey kit |

- The image holds the allow-list as ESM files plus their `.d.ts` under the vendor directory (`KET_UI_VENDOR_DIR`, default `/opt/ket/ui-vendor`), each file's sha256 recorded in a lock that the compiler checks. The editor's Monaco gets the same `.d.ts` files for completion and type errors.
- **More packages.** An instance admin adds a package with Op ui_kit.vendor_add `{package, version}` (`instance:admin`, audited): Ket downloads the npm tarball once, checks the registry `integrity`, refuses install scripts and packages with native code, stores it in `Ket.Storage` and lists it for every project. It is pinned for good (a new version is a new entry); compiles never touch the network. ui_kit.vendor_list shows the list with licences.
- Imports outside the allow-list are compile errors (`ui_import_not_allowed`, with "ask an admin to vendor it").

**As built (Milestone G, #374).** `Ket.UiKit.Vendor`:
- The image's vendor directory comes from `deploy/docker/ui-vendor` (an exact-pinned `package.json` and `package-lock.json`, `npm ci --ignore-scripts` in a Node build stage, plus `build.mjs`). `build.mjs` writes `ket-esm/*.js` ESM wrappers with explicit export names for the CommonJS runtime specifiers (`react`, `react-dom`, `react/jsx-runtime`, …). It also writes `lock.json`: `{version, packages: {name: {version, license}}, entries: {specifier: {file?, default}}, files: {path: sha256}}`.
- The lock is verified once per node, lock content and directory (memoized). A missing or tampered file fails every compile with a `ui_tool_missing` diagnostic naming it.
- `@ket/ui-kit` is not in the image directory. Its compile-time stand-in (`priv/ui_kit/ket-ui-kit`: `htmlUi`, `kit`, `KitInput` and the §3 types) is compiled into the release and written into each compile directory; the real runtime ships with the SDKs (#375).
- ui_kit.vendor_add downloads from `KET_UI_NPM_REGISTRY` with a 20 MB cap and checks the `integrity` SRI. It refuses `scripts.install`/`preinstall`/`postinstall`, `gypfile`, `.node`/`binding.gyp` files, absolute or `..` paths, over 5 000 files and over 64 MB unpacked.
- The tarball is stored in `Ket.Storage` at `ui-vendor/<sha256>.tgz`, and the row in `ui_vendor_packages` (instance backup class). Each node extracts it to `<tmp>/ket-ui-vendor/<sha256>/node_modules` on first use, re-checking the sha256.
- Dependencies are **not** resolved recursively: the result lists `missing` dependencies, which the admin vendors one by one. The most recently vendored version of a name is the one compiles use.
- Vendored names are accepted by the push check's allow-list (`Manifest.check` `ctx.packages`).
- ui_kit.vendor_list pages `@ket/ui-kit`, the pins and the admin packages, with `lock_sha` and `vendor_error` when the directory is broken.

## 6. Compilation on the server (`Ket.UiKit.Compile`)

### 6.1 Pipeline

For each changed item (on push, on "Compile" in the editor, or through Op ui_kit.compile on a working set of unsaved files):

1. **Collect** the item's files, the `component` items it imports (`@ui/<name>`) and its survey kit, into `<tmp>/src/`. Limits: 200 files, 2 MB of sources, 4 MB of assets per item.
2. **HTML snippets** (`index.html`) are sanitized and turned into a module on the sandbox pool (§6.4): inline `<script>` without `src`, `on*=` attributes, `javascript:` URLs and `<base>` are refused; `<script type="module" src="./behaviour.ts">` is allowed and bundled. The snippet becomes `export default` a component that renders the HTML through the kit's binder (§6.5).
3. **Type-check** TSX with the TS 7 native tsc (`KET_TSC_BIN`, 03 §9.2) against `@ket/ui-kit` and the vendored `.d.ts`: errors are diagnostics; the project setting `ui.require_typecheck` (default on) makes them fail the compile.
4. **Bundle** with esbuild (`KET_ESBUILD_BIN`, 0.28.2): ESM, `--jsx=automatic`, `--jsx-import-source=preact` (or `react`), `--alias:react=preact/compat --alias:react-dom=preact/compat` under runtime `preact`, `--minify`, `--target=es2020`, `--metafile`, vendored packages resolved from the vendor directory, the runtime (`preact`, `react`, `@ket/ui-kit/runtime`, `motion` core) left external and rewritten to the **shared runtime chunks** by relative content-hashed path (`./rt-preact-<hash>.js`), assets through `--loader:.png=file` (and the other asset types) with `--asset-names=[name]-[hash]`, the bundle under `MuonTrap.cmd` with a 10 s timeout.
5. **Tailwind**: the standalone CLI (`KET_TAILWIND_BIN`, 4.3.5) compiles `styles.css` (or a generated `@import "tailwindcss";` when the item uses utility classes without one) with source detection limited to the item's files, minified. For `sandbox: shadow` the output is rewritten for shadow roots: `:root` → `:host`, and the `@property` registrations (ignored inside shadow roots) are turned into plain initial values on `:host, :host *` so every `--tw-*` variable has its default. The look tokens are available as Tailwind theme variables (`bg-ket-surface`, `text-ket-fg`, `ring-ket-accent`, …) through a generated `@theme` block that reads the `--ket-*` custom properties.
6. **Hash and store**: every output file is named by its sha256, SRI `sha384` computed, stored in `Ket.Storage`; the `ui_versions.output` lists entry, CSS, assets, integrity and sizes.
7. **Budget**: gzipped JS + CSS of the item (without the shared runtime) against `budget_kb` (§6.6); assets are counted and listed but load only when referenced.

Compiles are cached by the item tree sha and the vendor lock; at most `KET_UI_COMPILE_CONCURRENCY` (default 2) run at once per node, so a push with many items queues.

### 6.2 Diagnostics

Every step reports diagnostics `{file, line, col, severity, code, message}` in one list: tsc, esbuild, Tailwind, the HTML sanitizer, the allow-list, the budget, and the kind contract (a `consent_banner` without a reachable deny action is an error, `consent_reject_missing`; a `survey` that never calls `submit` is a warning). The editor shows them as Monaco markers and in a problems list.

### 6.3 Why the standalone Tailwind binary

The server image has no Node; the Tailwind standalone CLI is a single static binary with the v4 compiler and its oxide scanner built in, the same model as the esbuild binary already there. The editor's preview uses the server's output (no browser-side Tailwind), so what the preview shows is what end users get.

### 6.4 Steps that need JavaScript

The HTML → module transform and React email rendering (§10) run on the **workerd sandbox pool** (03 §3), never on the BEAM and never in the dashboard, with the sandbox's memory and time limits (10 s per compile step).

### 6.5 HTML snippet bindings

An HTML snippet stays HTML. The kit's binder (part of the kit runtime, ≤ 1.5 KB gz) clones it into the mount and wires attributes:

- `{{ strings.title }}`, `{{ survey.questions[0].text }}`: text bindings (text nodes and attribute values; always escaped; URLs must be `http(s):` or `mailto:`);
- `data-ket-action="submit"` / `"dismiss"` / `"grantAll"` …: the kind's actions on click or form submit;
- `data-ket-each="survey.questions"` on a `<template>`, `data-ket-if="step == 2"` (a tiny expression grammar, no `eval`);
- `data-ket-input="<question id>"`: a native input bound to an answer; `data-ket-kit="<question id>"`: renders the kit input of that question;
- `data-ket-motion="enter:spring-subtle"`: a motion preset.

A snippet may add behaviour with a `<script type="module" src="./behaviour.ts">` that receives the same props.

### 6.6 Size budgets (gzipped JS + CSS per item, without the shared runtime)

| Kind | Default | Hard maximum (raise in `ui.json`) |
|---|---|---|
| `survey` | 12 KB | 40 KB |
| `survey_kit` (all inputs) | 8 KB | 24 KB |
| `consent_banner` | 6 KB | 16 KB |
| `feedback_widget` | 12 KB | 40 KB |
| `crash_dialog` | 8 KB | 24 KB |
| `in_app` | 10 KB | 40 KB |
| `component` | counted in its importers | — |

Over `budget_kb`: a warning in the editor and an error at deploy (`ui_over_budget`); raising `budget_kb` is the explicit opt-in, capped by the hard maximum. The editor shows a size meter with a per-module breakdown from the esbuild metafile.

**As built (Milestone G, #374).** `Ket.UiKit.Compile.run/1`, `Ket.UiKit.Tailwind`, `Ket.UiKit.Vendor`. Where it differs from the text above:

*Where compiles run*
- The push check compiles every item and puts the build into `ui_versions.output` (`compiled: true`, plus `build`: entry, chunks, css, assets, runtime `{family, imports, files}`, integrity, sizes, modules).
- A failed compile refuses the ref update like a manifest error.
- Compiling inside the push transaction is avoided with a new GitDeploy plug-in point, `prebuilds` (`config :ket, Ket.Scripts.GitDeploy, prebuilds: [Ket.UiKit.Source]`). It compiles the pushed items that have no version yet, outside the transaction and before the ref update, and reports `compiling <path> ... ok` lines. The tree check then hits the cache.

*HTML snippets*
- The HTML → module transform runs in Elixir (plain string building), not on the workerd sandbox (§6.4).
- The §6.1 step 2 refusals stay in `Manifest`.
- The generated module calls `htmlUi(markup, [behaviours])` of `@ket/ui-kit/runtime`. `<script type="module" src>` tags are bundled as behaviours, and `./assets/…` URLs are rewritten to their hashed names.

*Bundling and runtime chunks*
- esbuild builds the item. A survey kit gets a generated module with one lazy `import()` chunk per input (`--splitting`).
- The metafile is checked so every bundled input is inside the compile directory or a vendor `node_modules` (`ui_import_outside`).
- The metafile is also checked so every edge from the item or a component into `node_modules` names an allow-listed or admin-vendored package (`ui_import_not_allowed`), whatever syntax reached it (`require()` included); the push-time import scan also reads `require("x")`.
- tailwindcss, esbuild and tsc run with the server's environment cleared (`PATH` kept, `HOME`/`TMPDIR` = the compile dir).
- The kind contracts (`consent_reject_missing` and the warnings) are matched on the minified item JS, not the sources, so a comment or dead string does not satisfy them.
- Runtime specifiers stay external. They are rewritten to the **shared runtime chunks**, which are built once per node, lock and family (`preact`: preact, hooks, compat, jsx-runtime, `@ket/ui-kit/runtime`, motion, motion/mini; `react`: react, react-dom(/client), react/jsx-runtime, the kit runtime, motion, motion/mini, motion/react). Under `preact`, `react`/`react-dom` resolve to the compat chunk.
- Every file, runtime chunks included, is named `<sha256>.<ext>`, not `rt-<family>-<hash>`: names are renamed in dependency order, so a chunk's name covers its imports.
- Each file gets an SRI `sha384`, and is stored at `ui/<project>/<file>`. Scoped backups and restores now include those keys.

*Tailwind*
- Tailwind runs when the item has a `styles.css` or uses `class`/`className`/`clsx(` in its own or its components' files.
- Stylesheets may not use `@plugin` or `@config` (they run JavaScript), and `@import`/`@reference`/`@source` may only name `tailwindcss(/…)` or a `./` path without `..` (`@source inline(…)` allowed): `ui_css_not_allowed`, checked by `Manifest` and again before the CLI runs.
- The theme block is `@theme inline` mapping `--color-ket-*`, `--radius-ket` and `--font-ket` to `var(--ket-*)`.
- The shadow rewrite puts the `@property` initial values in a prepended `@layer properties{:host,:host *,:host *::before,:host *::after{…}}`.
- The image installs the glibc binaries only (`tailwindcss-linux-x64` / `-arm64`, sha256-checked); musl builds are not used.

*Type-check and kind contracts*
- tsc runs against the vendored `.d.ts` and the kit types, with `paths` for the aliases. `ui.require_typecheck` (default on; `false` makes it advisory) and `config :ket, Ket.UiKit, typecheck:` choose the mode. Without tsc there is an info diagnostic.
- Kind contracts: `consent_banner` without `denyAll` is an error (`consent_reject_missing`). Warnings: `survey` without `submit` (`survey_submit_missing`), `feedback_widget`/`crash_dialog` without `submit` (`ui_submit_missing`), `in_app` without `dismiss` (`in_app_dismiss_missing`). The contracts read the bundled item code (HTML: the markup's `data-ket-action`).

*Budget*
- `ui_over_budget` is a warning in a compile and on a free branch, and an error on an env-branch push.

*Cache and concurrency*
- The cache key is the sha256 of the compiler version, the vendor state's lock sha (which includes the admin packages), the project, kind, path, files, components, typecheck mode and whether the build is stored. The cache is a JSON blob at `ui-compiles/<key>.json` in `Ket.Storage`.
- Transient failures (`ui_tool_missing`, `ui_compile_timeout`, `ui_internal`, `ui_busy`) are not cached.
- At most `KET_UI_COMPILE_CONCURRENCY` compiles run at once per node (a duplicate Registry). Others queue for up to 120 s, then fail with `ui_busy`.

*Emails and tests*
- Email items (`templates/<key>/email.tsx`) are bundled only (neutral platform, front matter blanked). Rendering to Liquid is #378.
- The dev and test image has no Tailwind binary or real vendor directory. Tests use a fixture lock (`Ket.Test.UiVendor`) and a stand-in `sh` Tailwind. Golden names are byte-stable for that lock. `config :ket, Ket.UiKit, compile: false` keeps the #373 tests on the manifest-only path.

## 7. Lazy delivery

### 7.1 Descriptors in the boot payload

`GET /f/v1/bootstrap` and `POST /f/v1/evaluate` with `include: ["ui"]` return small descriptors for the UIs bound in the env (resolved per user for variants, §11):

```json
{ "ui": {
  "consent_banner": { "id": "uik_…", "v": "9f2c…", "rt": "preact@11.2.0", "js": "9f2c….js", "css": "41aa….css",
                      "sri": { "js": "sha384-…", "css": "sha384-…", "rt": "sha384-…" }, "sandbox": "shadow", "prefetch": "eager", "props": "static" },
  "survey:srv_…": { "id": "uik_…", "v": "…", "rt": "preact@11.2.0", "js": "….js", "css": "….css", "sri": { … }, "prefetch": "show" }
} }
```

About 250 bytes each; nothing else is sent until a UI is needed. Surveys and in-app messages carry their UI slot in the existing served definitions (`ui` key), so eligibility responses stay one round trip.

### 7.2 When files download

| `prefetch` | Downloads | Default for |
|---|---|---|
| `eager` | right after bootstrap, only when the UI must show now (no stored consent decision) | `consent_banner` |
| `idle` | in `requestIdleCallback` once the UI is eligible (survey or message eligible, trigger not fired yet) | `in_app` |
| `intent` | on pointer enter / focus of the trigger (the floating feedback button) | `feedback_widget` |
| `show` | when the trigger fires | `survey`, `crash_dialog` |

Files are served from `GET /u/v1/<sha256>.<ext>` (publishable-key origin rules, no auth: content is public by design and addressed by hash) with `Cache-Control: public, max-age=31536000, immutable`, `Cross-Origin-Resource-Policy: cross-origin` and CORS `*`; a hash the env does not use answers 404. The browser cache (and any CDN in front, 12 R-30 proxy config) keeps them; a new version is a new URL. Assets load only when the UI references them (images lazily, fonts with `font-display: swap`).

### 7.3 Loader, runtime and mounting

- `@ket/js` gets a lazy **UI loader** chunk (`ui.ts`, ≤ 4.5 KB gz; raised from 2 KB on 2026-12-08, owner, R-49) that holds the descriptors and, when a UI is needed, inserts `<link rel="modulepreload" integrity crossorigin nonce>` for the runtime chunk and the item chunk, then `import()`s the item (the module map uses the verified preloaded modules, so SRI holds for the whole graph), and fetches the CSS with `fetch(url, {integrity})`. `ket.init({nonce})` passes a CSP nonce; a page with `script-src` limited to its own origin plus the Ket host needs no `unsafe-inline` or `unsafe-eval`.
- The **kit runtime** (`@ket/ui-kit/runtime`, ≤ 5 KB gz, one shared chunk; raised from 4 KB on 2026-12-08, owner, R-49) mounts the item: `shadow` = a host element with an open shadow root, the CSS adopted as a constructed stylesheet (no inline `<style>`, works under strict `style-src`); `iframe` = a sandboxed `srcdoc`-free iframe from `/u/v1/frame.html` (`sandbox="allow-scripts allow-forms"`, the item loaded inside, props and actions over `postMessage` with origin checks), for UIs that need full CSS isolation or `position: fixed` against transformed ancestors. It applies the look tokens as `--ket-*` custom properties (the `@ket/ui` `derive` logic moves here), strings, `dir`, the focus trap for modal kinds, `prefers-reduced-motion`, and the action bridge to the SDK (`$ui_shown`, `$ui_action`, `$ui_dismissed` events with `$ui_id`, `$ui_version`, `$ui_variant`).
- **Fallback**: if the descriptor's files fail to load, fail SRI, throw while rendering or do not mount within 3 s, the loader shows the built-in UI of that kind (for `consent_banner` always) and reports `$ui_failed` with the reason.

### 7.4 Sharing React: one lazily loaded Preact runtime, React opt-in

Chosen: **Preact 11.2.0 with `preact/compat` as the default runtime chunk** (budget 6 KB gz), loaded once per page and shared by every custom UI on it; **React 19.3.1** (`react` + `react-dom/client`, budget 70 KB gz; raised from 62 KB on 2026-12-08 after measuring the production 19.3.1 build, owner, R-49) only for items with `"runtime": "react"`.

Why: a custom survey on a customer's page should cost about 15–20 KB, not 75; authors still write TSX with hooks and React-style components, and most React components work through `preact/compat` (the alias is applied at compile time, so `import { useState } from "react"` just works); two UIs on a page share one runtime download. Libraries that depend on React internals (`motion/react`, some headless UI packages) are refused under runtime `preact` with a diagnostic that offers the switch; the editor shows the cost of the switch in the size meter. Built-in `@ket/ui` UIs need no runtime at all.

### 7.5 Customer apps that already use React

`@ket/react` gets `<KetUi slot="survey:srv_…" />` and `useKetUi(slot)`: with `runtime: "react"` items the host app's React renders the item directly (the item chunk is built with `react` external and resolved to the app's copy through the loader), so a React app downloads no second React. Under `preact` items the component mounts the item in its own root as on any page.

### 7.6 SDK size lines (02 §14.4, `scripts/ci/sdk-size.mjs`)

New lines: "+ UI loader (lazy)" 4.5 KB, "+ UI kit runtime (lazy, shared)" 5 KB, "+ Preact runtime (lazy, shared)" 6 KB, "+ React runtime (lazy, opt-in)" 70 KB (loader, kit runtime and React raised to the measured sizes on 2026-12-08, owner, R-49). The core budget does not change; per-item budgets are the compiler's (§6.6).

### 7.7 Mobile SDKs

- **Android (`packages/sdk-kotlin`, v1)**: custom UIs whose `platforms` include `android` render in a `KetUiHost` view (a `WebView` with Ket's local shell page, the same chunks from `/u/v1/` with SRI, cached on disk by hash, props and actions over a `@JavascriptInterface` bridge, look and strings as on the web, dark mode and font scale from the system). Why: the Android SDK has no native survey, banner or widget UI yet, so this gives Android apps surveys and in-app UIs at once from one source, with no second compiler or DSL. Default `platforms: ["web"]`, because a webview is heavier than native views; the editor's device frames include an Android preview.
- **iOS, Flutter, React Native** are Later (R-7); each gets the same host when it ships (React Native can render `runtime: "react"` items natively later; not planned).
- **Emails** are platform independent.

**As built (Milestone G, #375).** `Ket.UiKit.Delivery`, `KetWeb.Edge.UiFiles`, `@ket/js` `ui.ts`, `<KetUi>`/`useKetUi`:

*Descriptors*
- `POST /f/v1/evaluate` with `include: ["ui"]` (and optional `ui_preview`) adds `ui` (slot → descriptor) and `ui_look` (the env's widget look inputs; the loader derives the tokens with `@ket/ui` `derive`, exported as `@ket/ui/look`). `GET /f/v1/bootstrap?include=ui` takes the user as `anonymous_id`/`app_id` plus `locale` and `ui_preview`.
- A descriptor also carries `kind`, `pre` (every module of the static graph as `[file, sri]`: the runtime chunks, the item's chunks and the entry; a kit's lazy inputs are left out), `modal` (feedback widget, crash dialog), `motion`, `str` (`[file, sri]` of the chosen locale's strings), `locale` and `dir`. `v` is the `uiv_` id.
- Survey slots: a served survey carries `ui: {template, kit}` (the `survey:<id>`/`survey` and `survey_kit:<id>`/`survey_kit` descriptors).
- Variants: the binding's flag (or its experiment's flag) is evaluated on the server for the request (client visibility does not matter), its variant mapped to the item variant; the flag exposure is recorded with `$eval_source` `ui`. A `variants/<key>/` overlay is checked and compiled at push time into `build.variants.<key>` (its own files and strings); a props-only variant sends its `props` as `data`.
- Strings: at push time each locale's strings (the default locale's keys under it) are stored content-addressed as `<sha256>.json` (`build.strings`), so a client loads only its locale. The locale is the context's `locale`, then `user.props.$locale`, then `Accept-Language`; exact tag, then language, then the default. `dir` is `rtl` for the manifest's `locales.rtl` and ar/he/fa/ur.

*Files*
- The URL is `/u/v1/<publishable key>/<sha256>.<ext>`: the env comes from the key (never a secret key), and the key sits in the path so the chunks' relative imports stay in the env. The env's file set (deployed versions with variants and strings, live preview links' versions) is cached 30 s per node and recomputed on a miss, so only removals lag. Requests take a token of the key's flag bucket. The org slug `u` is reserved.
- `/u/v1/<key>/frame.html` and `frame.js` (`priv/ui_kit/frame`) are the iframe host page.

*Mounting*
- The kit runtime is `priv/ui_kit/ket-ui-kit/runtime.js`, compiled into every runtime family. `@ket/ui-kit/render` is generated per family (Preact `h`/`render`, React `createElement`/`createRoot`). The entry of a shown kind re-exports the item and `mountUi` as `__ket_mount`, so the loader mounts with the item's own runtime instance and a `react` item always renders with its own React. `<KetUi>` mounts it inside its element, without sharing the host app's React (§7.5's shared React is not built).
- `mountUi`: a `<ket-ui>` host with an open shadow root and `:host{all:initial}`. It adopts the look tokens (both schemes for `auto`) and the item CSS as constructed stylesheets. It sets `dir`/`lang`, `data-reduced-motion`, runs the motion presets with WAAPI (`animate`, exits reversed at 0.7×), and traps focus with Escape for modal kinds.
- The HTML binder supports §6.5 except `data-ket-kit` (#376). Actions on forms receive the form fields; `data-ket-arg` passes a value. Behaviour modules' default export gets the props plus `root`.
- iframe mode: a full-viewport transparent sandboxed iframe of `frame.html`; props are sent as JSON and actions come back as messages.

*Loader*
- `options.ui` loads the lazy loader chunk; `options.nonce` goes on the modulepreload links. A failed load, a failed SRI check (a preload's `error`), a throw or more than `options.ui.timeoutMs` (3 s) shows the caller's `fallback` and sends `$ui_failed` with `$ui_reason`. Events carry `$ui_id`, `$ui_version`, `$ui_variant`, `$ui_slot`, `$ui_kind`; `$ui_shown` adds `$ui_load_ms`; `$ui_action` names the action. A preview link sends none.
- `ket.ui`: `show(slot, {props, actions, fallback, target, closeOn})`, `prefetch`, `eligible` (eager/idle), `intent(el, slot)`, `descriptor`, `ready`, `refresh` (after identify).
- A bound consent banner shows by itself while `consent.needsPrompt` (`options.ui.auto: false` turns this off). Its actions are `grantAll`, `denyAll`, `save`, `openPreferences`, `dismiss`. Its fallback is `<ket-consent-banner>`.
- `?ket_ui_preview=<uip_>` is kept in sessionStorage for the tab; a pill offers Replay and Close.
- The lazy-load contract runs in Playwright on a fixture page (`apps/web/e2e/sdk-ui`, `pnpm --filter web e2e:sdk-ui`). The sdk-size lines are in `scripts/ci/sdk-size.mjs`; the Preact line is skipped where the vendor directory is not installed.

**As built (Milestone G, #381).** Android webview host in `packages/sdk-kotlin`:
- Server: `POST /f/v1/evaluate` takes `ui_platform` (`web` default, `android`; anything else is a 400) and `GET /f/v1/bootstrap` `?ui_platform=` (an unknown value is `web`); descriptors keep only items whose `platforms` include it.
- `:core` (plain JVM, so the protocol is tested without a device): `ket.ui` (`KetUi`) loads the descriptors with `ui_platform: "android"`, caches them per identity in the prefs (written once storing is allowed, also at a show, for offline starts), and serves files from a disk cache by hash (`KetPlatform.uiDir`; the Android init uses `cacheDir/ket-ui`). Every file is checked against the sha256 in its name and its SRI, on download and on every cache read; a bad cache entry is deleted. `UiSession` speaks the frame page's protocol (`ket-ui:ready/init/mounted/failed/track/action/result/update/close`), builds `env` (`platform: "android"`, `fontScale`), the look tokens (a Kotlin port of `@ket/ui` `derive`, checked against the web values) and the kinds' default actions: the consent banner records the decision (source `banner`), the survey keeps `answer`/`next`/`back` state and `submit` sends a `ket.feedback` envelope (source `survey`, `metadata: {survey_id, answers}`; `ket.postFeedback`/`sendFeedback` are new public API), the feedback widget and crash dialog submit feedback. `ket.ui.checkSurvey()` asks for the served survey with its `ui`.
- `:sdk`: `KetUiHost` (a transparent `FrameLayout` with a `WebView`) loads the shell page asset `ket-ui/shell.html` with `loadDataWithBaseURL(<host>/u/v1/<pk>/)`, answers `shouldInterceptRequest` under that base from the cache (404 for anything else; links open outside), bridges `KetBridge.post` to the session on a worker thread, applies the font scale as text zoom, and calls the fallback on a failure or after 3 s. Mounting uses the kit runtime with `sandbox: "none"` (the WebView is the isolation, as in the iframe page).
- Not built: survey kits (`survey_kit` descriptors) in the host, an `in_app` auto-show (the app calls `show`), and the editor's Android device frame (#380).
- Tests: `UiTest` (`:core:test`), the instrumented `KetUiHostTest` (`:sdk:connectedAndroidTest`, needs a device or emulator), and the shell page in Chromium (`apps/web/e2e/sdk-ui/android-shell.sdk.ts`).

## 8. Script-driven props (ui.props)

An item with `"props": "script"` gets its props from a planned provider hook family **ui.props:&lt;item path&gt;** (script API ui.item(path).props; role provider / pick; request path; 200 ms / 1 s; fail-open: the static props stand; `test_kind` user_context, 18 §4.1) called when the UI is about to show (`POST /f/v1/ui/props` with the slot, after the trigger), so the boot payload stays small. Use cases: personalised copy ("You have 3 unused seats"), an offer to show, the user's plan. The result is merged into `data` and validated against the item's `props_schema` in `ui.json`; it never carries other users' data (the hook sees only the requesting user, as `flags.evaluate:<key>` does). The family lands with #377 in `HookCatalog` with its role fields (17 §3.3) and test fields (18 §4).

**As built (Milestone G, #377).** `Ket.UiKit.Props`, `KetWeb.Edge.Flags`, the `ui_kit.props` Op:

- The hook is `ui.props:<item path>` (row 42 of `Ket.Scripts.HookCatalog`; script API `ui.item(path).props = fn`, the new script global `ui`; ctx `UiPropsContext`, result `UiPropsResult | undefined`). It is keyed, request path, fan-out pick, 200 ms default and 1 s maximum, fail mode `open`, and has no effects.
- `POST /f/v1/ui/props` takes `{slot, context?, ui_preview?}` (pk with the user token, or sk) and answers `{props, source: "script" | "static", reason?}`. The slot is resolved as for `include: ["ui"]`: the binding, the user's variant, a live preview link, the base slot when `in_app:<key>` or `survey:<id>` has no binding of its own. A static item answers its `data`.
- The ctx holds the requesting user only (`FlagHook.hook_user/2` over `Ket.Flags.Snapshot.context/3`, as `flags.evaluate:<key>` does), the item (`id`, `path`, `kind`, `version`, `variant`), the slot, the static props, the locale and the rest of the context.
- An object result is merged over `data`. It must fit 64 KiB and match `props_schema`, which is the `Ket.Flags.Schema` subset. A push with a `props_schema` outside that subset is refused; `props: "script"` without a schema is a warning.
- Fail-open: the static props stand with `reason`, one of `no_handler`, `undefined`, `failed`, `invalid_props` (plus `error`, the failing path) or `too_large`.
- The SDK loader fetches the props beside the item's files when the descriptor says `props: "script"` (`options.ui.propsTimeoutMs`, default 1.5 s, then the static props). Precedence: the caller's contract props, then the script props, then `data`.
- `ui_kit.props` (`ui:read`, `POST /api/v1/environments/:env_id/ui-kit/props`) runs the same resolution for a chosen context with secret-key semantics. It is the member's test of the hook.
- Test fields (R-37) are on the family as `test` (`kind` `user_context`, `input` JSON Schema `{slot, context}`, `example`). `hooks.json` exports them as `test_kind`, `test_input` and `test_example`, only for this family for now.
- Not built yet, waiting for its dependencies:
  - #340 (hook roles) will add the role fields of 17 §3.3 (role `provider`, mode `pick`) to the family. The current catalog row carries the same behaviour through `request_path` and fan-out `pick`.
  - #364 (entry-point discovery) will list `ui.props:<path>` handlers in `scripts.entry_points` and give every family the test fields (`group`, `icon`, `test_kind`, `test_input`, `test_example`) with the `hook-test-inputs` check. Until then the `ui_kit.props` Op is the test input.

## 9. Survey templates and the input kit

### 9.1 Template

A survey template (`ui/survey/<name>/`) is the survey's frame: container and placement (modal, popover, bottom sheet, inline), header, progress, the question area, navigation, thank-you and error states, motion between steps. It renders questions by asking the kit for each question's input: `<KitInput question={q} />` (TSX) or `data-ket-kit="<question id>"` (HTML).

### 9.2 Kit

A kit (`ui/survey_kit/<kit>/`) maps question types to input components in `kit.json`:

```json
{ "inputs": {
    "rating": "inputs/rating.tsx", "nps": "inputs/nps.tsx", "csat": "inputs/csat.tsx", "ces": "inputs/ces.tsx",
    "stars": "inputs/stars.tsx", "thumbs": "inputs/thumbs.tsx", "emoji": "inputs/emoji.tsx",
    "choice": "inputs/choice.tsx", "multi": "inputs/multi.tsx", "text": "inputs/text.tsx", "long_text": "inputs/long-text.tsx",
    "matrix": "inputs/matrix.tsx", "ranking": "inputs/ranking.tsx", "slider": "inputs/slider.tsx",
    "number": "inputs/number.tsx", "date": "inputs/date.tsx", "email": "inputs/email.tsx", "statement": "inputs/statement.tsx" },
  "custom": { "color-pick": { "component": "inputs/color-pick.tsx", "label": "Color pick",
                              "settings_schema": { "type": "object", "properties": { "palette": { "type": "array", "items": { "type": "string" } } } },
                              "value_schema": { "type": "string", "pattern": "^#[0-9a-f]{6}$" } } } }
```

Every input implements `KitInputProps<T> = { question, value: T | undefined, onChange(v: T): void, onCommit(): void, error?: string, ids: {label, description, error}, look, strings, env }` and owns its accessibility (label association, keyboard, `aria-invalid`). Types the kit omits fall back to the built-in kit's input, so a kit can restyle three inputs and keep the rest.

- The **default kit** is `@ket/ui-kit`'s, published in the gallery as source to fork.
- **Custom input types** (`custom:<name>`): the survey editor's "Add question" lists them with a settings form generated from `settings_schema`; answers are validated on submit against `value_schema` by `Ket.Feedback` (`400 invalid_input:answer_invalid`), and results show them as JSON values (with a count by value when the schema is an enum or a string with ≤ 50 distinct values).
- Surveys gain `ui: {template: uik_…, kit: uik_…}` (Op `surveys.update`; env default in the binding of slot `survey`); the survey editor's live preview renders with the chosen template and kit.

**As built (Milestone G, #376).**
- Kit runtime: `kit.js` beside `runtime.js` in `@ket/ui-kit`. `kit(inputs, custom, mount)` (the compiled kit module calls `kit` of its own family's runtime, so a kit renders with its own Preact or React under a template of either). `<KitInput question={q} />` mounts the input as a DOM island (`Host` of the generated `@ket/ui-kit/render`, which now also exports `h`) and reads `value`, `onChange` (`actions.answer`), `onCommit` (`actions.next`, as a click on a score moves on in the built-in renderer), `ids`, `other` (`{value, onChange}` for the `<id>.other` text), look, strings, env and the kit from the survey on screen (one custom survey at a time). HTML templates use `data-ket-kit="<question id>"` or `data-ket-kit="current"`. Types the kit omits, a custom type it lacks, or an input that fails to load render with `kit.fallback`: the SDK and the dashboard pass `@ket/ui/survey`'s `builtinKit()` (the renderer's own inputs in a nested shadow root themed by the template's `--ket-*` tokens), so answers equal the built-in renderer's.
- Question types are the built-in seven (`nps csat ces rating single_choice multi_choice open_text`), not the longer list above; a kit maps those. Custom types are `custom:<name>` (`^[a-z0-9][a-z0-9_-]{0,63}$`) with `settings` (≤ 8 KB) and `value_schema`; schemas are the `Ket.Flags.Schema` subset (a kit's `settings_schema`/`value_schema` outside it fails the push). Version outputs carry `kit_custom` (`{name: {label, settings_schema, value_schema}}`). surveys.create/update copy the kit's `value_schema` into the question (the survey's `ui.kit`, else any survey kit of the project defining the type) and check `settings`; `Ket.Feedback` validates answers against it on submit (`400 invalid_input`, reason `answer_invalid`); logic takes `answered`/`skipped`; results count by value (JSON-encoded unless a string) while there are ≤ 50 distinct values. The built-in renderer shows a custom type without its kit as a text field read as JSON.
- `surveys.ui` (migration `20261231220376_add_survey_ui`): `{template, kit}` as `uik_` ids; the Ops take a `uik_` id or repo path and check the kinds; null clears. A served survey's `ui` is the `survey:<id>` binding, else the survey's own item (the version its env runs), else the env `survey` binding (the kit likewise). The SDK renders a survey with a template through the UI loader (`ket.ui.show` takes `descriptor`; `ket.ui.load(descriptor)` imports a kit module): props `{survey, step, answers, kit, error}` (`error: "required"` while a required question is unanswered), actions `answer`, `next` (submits after the last question on the logic path), `back`, `submit`, `dismiss`; a failed template shows `@ket/ui/survey`.
- The default kit is the `survey_kit` scaffold of ui_kit.create (every type, in TSX: `inputs/scale.tsx`, `inputs/choice.tsx`, `inputs/text.tsx`); the starter gallery (ui_kit.starters) is #380.
- Survey editor: a Look panel with Template and Input kit pickers ("Environment default" leaves the bindings in charge), the kit's custom types in Add question (a Puzzle icon) with a settings form generated from `settings_schema` (strings, enums, numbers, booleans, string lists; JSON otherwise). The preview renders with the chosen template and kit through Op ui_kit.preview_files (added): `POST /api/v1/projects/:project_id/ui-kit/preview-files` `{items (≤ 10), env_id?, locale?}` returns the descriptors (the env's version, else the newest) and a one-hour base path `/api/v1/ui-preview/<token>/` (`KetWeb.UiPreview`, signed by `Ket.Storage.presign_get/3` for `ui/<project>/preview`) serving the project's compiled files; it falls back to the built-in preview when the template has no compiled version.

## 10. React email templates

Email bodies may be written in React Email: `templates/<key>/email.tsx` default-exports a component built from `react-email` 6.11.14 components (with its `Tailwind` component for utility classes). It is a fourth source format beside #211's MJML, HTML and text, with the same front matter (subject, preheader), variables (05 §11.5.2, plan/g), validation (CAN-SPAM for marketing), preview and test send.

Two render modes, set in the template's front matter `render:`:

- **`static`** (default): compiled once per template version on the sandbox pool with `@react-email/render` 2.3.1 into HTML whose variable parts are Liquid. The component receives a variables proxy: `<V path="user.props.firstName" fallback="there" />` emits `{{ user.props.firstName | default: "there" }}`, `<If when="user.props.plan == 'pro'">` emits `{% if %}`, `<Each of="vars.items" as="item">` emits `{% for %}`, links built with `href={v("ket.preferences_url")}` stay placeholders. The output is an ordinary Liquid HTML template rendered per message by #211 (≤ 1 ms for 50 KB), so broadcast throughput does not change. Plain text comes from the same render with `plainText: true`.
- **`per_message`**: the component runs per recipient on the sandbox pool with real variables as props, for logic Liquid cannot express. Throughput is bounded by the pool (the broadcast planner of #118 throttles to the pool's capacity and shows the estimate before sending); each render has a 200 ms limit and a failure fails that delivery as a template error.

The template editor (#216) gets a TSX mode with the same Compile button, diagnostics, per-locale preview (desktop, mobile, plain text) and an "HTML output" tab.

**As built (Milestone G, #378).** `Ket.Messaging.Templates.ReactEmail`; the template part is `tsx` (stored content `locales.<loc>.tsx`, repo bodies `*.tsx`).
- The email bundle's entry is generated by `Ket.UiKit.Compile` (`__ket_email.js`): the template plus `@react-email/render`, exporting `__ketRender`. It runs on the sandbox pool (the default pool without sandbox processes) under the key `ket-email:<sha12>:-`, with no bridge context. Renders run one at a time per isolate.
- The helpers are `@ket/ui-kit/email`: `V`, `If`, `Each`, `v()`. In `static` mode the props are one variables proxy per namespace root, so `${user.props.firstName}` prints `{{ user.props.firstName }}`. Helpers and proxies print **tokens** `[[ket<nonce>:<hex of the Liquid>]]`, decoded after the render. The nonce is new per render, and hex survives the plain-text pass upper-casing headings.
- `static`: the compile renders once and stores `html`/`text` Liquid (`format: "tsx"`, `render`), then the #211 checks run on them (variables, CAN-SPAM). Sends are plain Liquid, with no sandbox call.
- `per_message`: the same compile render validates the template, and the version keeps `bundle: {file, text}`. Each send runs the component with the recipient's namespace as props (`message_ms`, default 200 ms). The output is split into the helpers' Liquid and the component's own text. That text goes in as data (`ketseg.*`, printed raw because React escaped it), so recipient text is never parsed as Liquid. A failure is a `template_invalid` render error for that delivery only.
- Front matter `subject`/`preheader` fill parts the content lacks. Repo `.tsx` bodies keep their front matter and line numbers.
- Compile errors carry `line N, column M` and the UI compiler's code as `reason`. templates.validate returns `compiled`: per locale the parts as sent (the HTML output tab).
- Broadcasts (#118) whose send nodes use a `per_message` template run at `min(engine rate, ReactEmail.capacity())`. Capacity is ready sandbox processes × 1000 / `message_ms`. Chunks are scheduled one page per `1000 / rate` s, and the run records `rate` and `render` for the ETA.

## 11. Bindings, variants and locales

### 11.1 Bindings

A binding says which item serves a slot in an env: `consent_banner`, `feedback_widget`, `crash_dialog`, `survey` (env default template and kit), `survey:<srv_…>` (one survey), `in_app` (env default layout), `in_app:<message key>`. Op ui_kit.bind `{env_id, slot, item, variants?}` (`ui:deploy`, audited, approval-gated like a deploy in protected envs); ui_kit.unbind returns the slot to the built-in UI. A binding names an item; the version is the one the env's deployed commit holds.

### 11.2 Variants (A/B)

`variants/<key>/` overlays replace base files (or `ui.json` `variants: {key: {props}}` change props only). A binding maps the variants to an experiment (05) or a multivariate flag: `{"experiment": "exp_…", "map": {"control": null, "calm": "calm"}}`. The server resolves the variant per user while building descriptors (the exposure is logged as the experiment's), `$ui_shown` carries `$ui_variant`, so conversion metrics such as "survey completed" or "consent granted" compare variants in the experiment results.

### 11.3 Locales

`strings/<locale>.json` per item; the SDK picks the user's locale (`$locale`, then the device, then `locales.default`), missing keys fall back to the default locale, RTL locales set `dir="rtl"`. The compile reports missing keys per locale; only the chosen locale's strings are sent (inside the descriptor's props request or a per-locale strings file `…/<hash>.<locale>.json`, also immutable).

## 12. Agent: workspace kind `ui_kit`

- Workspace `{kind: "ui_kit", item, branch, files, entry, ui_kind}`, rendered into the agent's context like `script` (07). The agent answers with `workspace_propose` diff cards (Accept into editor / Reject).
- Tools (Ops, so MCP has them too): ui_kit.compile (diagnostics and sizes), ui_kit.starters, ui_kit.files, and two dashboard-side tools that exist only while the editor is open: `ui_preview_snapshot` (the preview frame captured with `modern-screenshot` 4.7.0, already in `@ket/ui`, in the requested device frame, scheme and state, returned to the model as an image) and `ui_a11y_check` (axe-core 4.14.1 run inside the preview frame, plus Ket's own checks of §13.4). Over MCP without a dashboard the agent gets compile diagnostics and the static checks only.
- "Create with agent" (gallery) and "Edit with agent" (editor): the agent writes the files, compiles, snapshots light and dark at mobile and desktop width, runs the accessibility check, fixes what fails (at most 3 rounds), and proposes the result with its screenshots and the check summary in the card.
- The agent's changes show their summary and a "Show changes" diff (Linear quality pass rule).

**As built (Milestone G, #379).**
- Workspace `{kind: "ui_kit", project_id, item, path, ui_kind, branch, entry, files, preview, problems, site_image}`: `preview` true when the editor can answer the dashboard-side tools, `problems` the editor's failing checks (Fix with agent), `site_image` a PNG/JPEG/WebP data URL (≤ 2 MB, counted apart from the 256 KiB workspace cap) sent to the model as an image part.
- `ui_preview_snapshot` and `ui_a11y_check` are agent-local tools offered only to a run whose first message carries a ui_kit workspace (the tool list stays fixed per run). A call is a card (`wsc_…`, kind `client`) the open editor answers through `agent.proposals_decide` approve with `output {text, image}` (reject when it cannot run); the screenshot reaches the model as an image part of the tool message. Both take `files` (changed files over the buffer) so the agent sees its draft before proposing.
- `workspace_propose` takes `files` (path → complete content), `delete`, `checks` and `screenshots` (snapshot call ids) for a UI Kit item; the card shows the summary, the check line, the screenshots and "Show changes" (the diff against the buffer); Accept puts the files into the editor as unsaved changes (Undo in the toast).
- Snapshots are taken in the preview frame (`apps/web/public/ui-preview.js`) with `modern-screenshot` 4.7.0, falling back to serializing the rendered shadow tree with computed styles into an SVG `foreignObject` drawn on a canvas. `ui_a11y_check` runs Ket's own checks (§13.4 as built) plus axe-core 4.14.1 over the stage. As built (Milestone G leftovers, #379): `apps/web` depends on both (pinned); the frame is an opaque origin and cannot import from the dashboard, so the parent loads their source lazily (`?raw` chunks, only when a check or snapshot is asked for) and posts it once per frame load; the frame runs each from a `blob:` URL. axe's `color-contrast` and `target-size` stay Ket's checks (they read the item's real background and the device frame) and page-level rules (`region`, landmarks, `page-has-heading-one`, `bypass`, `document-title`, `html-has-lang`) are off, since an item is a fragment of the customer's page; violations come back as rule `axe` with the axe rule id, at most 5 nodes per rule.
- "Create with agent" in the gallery creates the item (blank or a starter) and opens the editor with the agent tab sending the prompt, with the optional site screenshot as `site_image` and as the preview's host backdrop. A URL of the site is not fetched.
- Over MCP the agent has ui_kit.compile, ui_kit.starters and ui_kit.files (diagnostics and the kind-contract checks); the dashboard-side tools do not exist there.

## 13. The UI Kit page (`/:org/:project/:env/ui-kit`, `apps/web/DESIGN.md`)

A sidebar entry next to Feedback and Messaging. No page description copy.

### 13.1 Gallery

Items of the project by kind, each with a live thumbnail (rendered from its first fixture, light and dark, captured client-side and stored as the item's thumbnail asset), its bindings per env as chips, size against budget, last commit. **Starters**: the built-in UIs as editable source plus designed starters per kind (Minimal, Soft, Glass, Bold, Compact, Playful), each with a preview; "Use starter" copies it into `ui/<kind>/<name>/` on a branch. "Create with agent" takes a prompt and an optional screenshot or URL of the customer's site to match.

### 13.2 Editor (`/ui-kit/$itemId`)

File tree (with "Add file", locales, variants, fixtures), Monaco for TSX, HTML, CSS (Tailwind class completion from the vendored version's class list) and JSON, a **Compile** button (⌘B; ⌘S saves = commits; compile also runs 800 ms after edits), diagnostics as markers and in a problems list, the size meter with the module breakdown, the Agent tab, and **Deploy** (moves the env branch or opens a deploy request) and **Bind** (§11.1).

### 13.3 Live preview

- Device frames: phone, tablet, desktop, Android webview, a custom width; zoom; rotate.
- Light / dark / auto; the env's **3-input OKLCH theme** (accent, background, contrast) with the widget studio's controls reused, plus radius and font; changes preview instantly and can be saved as the env look (`feedback_settings` `look`) or as the item's own defaults.
- **States** from `fixtures/*.json` (first question, last question, validation error, thank-you, loading, offline) and a props editor; "Random realistic data" fills long names, RTL text and empty values (worst-case data).
- A **host page backdrop**: a blank page, a generic app layout, or a screenshot of the customer's site, so placement and contrast are judged in context.

### 13.4 Feel: motion and accessibility

- **Motion presets** (none, fade, slide, scale, spring-subtle, spring-bouncy, sheet) with a curve editor (cubic-bezier handles, or spring stiffness, damping and mass), duration, stagger for lists, "Replay", "Slow motion 0.25×", and a reduced-motion preview. Presets compile to `motion` 14.14.0 calls in `@ket/ui-kit` (`animate`, springs), so they work on both runtimes; exits are faster than enters by default (DESIGN.md).
- **Accessibility checker**: axe-core results, contrast of every text/background pair in light and dark with the look tokens (WCAG 2 AA, and APCA as information), focus order overlay, keyboard walkthrough mode (Tab/Shift-Tab/Esc/Enter with the focus ring shown), focus-trap check for modal kinds, target size ≥ 24 px, reduced-motion respected, labels on every input, the `consent_reject_missing` rule. Failing checks show in the problems list; "Fix with agent" sends them to the agent.

### 13.5 Locales, variants and history

A locale matrix (keys × locales, missing in red, inline edit, "Translate with agent"), RTL preview; the variants tab (create a variant from the current files, preview side by side, bind to an experiment or flag); history = the commits that touched the item, a diff between any two versions (files and a visual before/after of the preview), "Restore" as a new commit.

### 13.6 Preview on my site and Get code

- **Preview on my site**: Op ui_kit.preview_link creates a signed link token (`uip_…`, 24 h, one env, one version and variant); opening the customer's page with `?ket_ui_preview=<token>` makes the SDK show that version of the item in place (a small "Preview" pill offers Close and Replay), ignoring eligibility and caps, sending no events. A **bookmarklet** does the same on any page that already runs the SDK. The token is checked by the server when the SDK asks for the descriptor; expired or revoked tokens show nothing.
- **Get code**: the SDK snippet with `ui` enabled, `<KetUi slot=… />` for React apps, the nonce option for strict CSP, and a download of the item's files.

**As built (Milestone G, #380).** Routes `ui-kit` (gallery), `ui-kit/starters`, `ui-kit/bindings` and `ui-kit/$itemId` (editor), `apps/web/src/components/ui-kit/`. Where it differs from the text above:
- Thumbnails are live, not stored: each card compiles its item (`ui_kit.compile` with `inline`) when it scrolls into view and renders it in a still preview frame (a 640 px host, the dashboard's scheme). No thumbnail asset is captured.
- The preview frame is a static page, `apps/web/public/ui-preview.{html,js}`, framed with `sandbox="allow-scripts"` (opaque origin). The compiled entry is imported as `data:` modules, which the dashboard CSP forbids, so that page has its own CSP: `default-src 'none'; script-src 'self' data: blob:; style-src 'self' 'unsafe-inline' data: blob:; font-src data: blob:; img-src data: blob:; media-src data: blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'self'`, and the dashboard CSP adds `frame-src 'self'`. `apps/web/e2e/serve.mjs` serves both; the Phoenix SPA plug must do the same.
- The accessibility checker runs Ket's own checks inside the frame (contrast of text over its real background, target size, accessible names, alt text, dialog labels, modal focus trap, reduced motion), axe-core 4.14.1 (§12 as built) and the compile diagnostics.
- Motion presets live in `ui.json` `motion` (`enter`/`exit`: preset, easing, duration, stagger, or a spring `{stiffness, damping, mass}`); `@ket/ui-kit` gains `springEasing` and `motionSpec`, which turn a spring into a CSS `linear()` easing so both runtimes share it.
- Deploy writes the saved files to `env/<slug>` with ui_kit.update_files (a deploy request where the env is protected). History "Restore" loads the old files into the editor as unsaved changes; saving makes the new commit.
- The Look popover previews accent, background, contrast and radius; saving them as the env look or item defaults is not built. Zoom and a custom width are not built. "Create with agent" and the Agent tab are #379.
- The locale matrix has an AI wand per key and per locale (all missing keys): ui_kit.translate (§14) drafts, the cells show the drafts to review and edit, and Save commits them.

## 14. Ops (registry: REST, OpenAPI, MCP, agent tools; R-3)

| Op | Permission | Effect |
|---|---|---|
| ui_kit.list, ui_kit.get, ui_kit.files, ui_kit.history, ui_kit.diff | `ui:read` | items with kind, path, versions per env, bindings, sizes; files at a ref; commits and diffs |
| ui_kit.create, ui_kit.update_files, ui_kit.duplicate, ui_kit.delete | `ui:write` | commit files on a branch (create from a starter or empty; delete refuses an item bound in any env) |
| ui_kit.compile | `ui:read` | compile a working set (unsaved files) or a ref; diagnostics, sizes, preview URLs (short-lived, member-only) |
| ui_kit.starters | `ui:read` | the starter gallery |
| ui_kit.bind, ui_kit.unbind, ui_kit.bindings | `ui:deploy` (bindings: `ui:read`) | §11.1; audited, approval-gated in protected envs |
| ui_kit.preview_link, ui_kit.revoke_preview_link | `ui:write` | §13.6; audited |
| ui_kit.vendor_list | `ui:read` | the allow-list with versions and licences |
| ui_kit.vendor_add | `instance:admin` | §5 |
| ui_kit.stats | `ui:read` | shown, actions, dismissals, failures (with reasons) and load time per item, version and variant |
| ui_kit.props (added, #377) | `ui:read` | the props a UI bound to a slot gets for a context, its `ui.props` hook included (§8) |

**As built (Milestone G, #374).**
- ui_kit.compile: `POST /api/v1/projects/:project_id/ui-kit/compile`, `{item (uik_ id or path, also a new path), ref | env_id, files: [{path, content, encoding, delete}], typecheck}`. It returns the manifest output, the build and the diagnostics.
- A working set is compiled but not stored. Preview URLs are left to #375/#380 with the preview links.
- ui_kit.vendor_list: `GET /api/v1/projects/:project_id/ui-kit/vendor`.
- ui_kit.vendor_add: `POST /api/v1/orgs/:org_id/ui-kit/vendor`, `instance:admin`. The download runs in `prepare`, outside the transaction.

**As built (Milestone G, #375).**
- ui_kit.preview_link: `POST /api/v1/environments/:env_id/ui-kit/preview-links`, `{item, version?, variant?, ttl_minutes? (1..1440)}`. The default version is the env's deployed one, else the item's newest. The answer is the link with `param` and a `bookmarklet`. The token is the `uip_` id; revoking deletes the row (migration `20261231220375_create_ui_preview_links`, env backup class).
- ui_kit.revoke_preview_link: `DELETE …/preview-links/:id`.
- ui_kit.preview_links (added): `GET …/preview-links`, the live links, paged.
- ui_kit.preview_files (added, #376): see §9 as built.

**As built (Milestone G, #380).**
- ui_kit.starters: `GET /api/v1/projects/:project_id/ui-kit/starters`, `{kind?, content? (default true)}`. Per shown kind the default source and six designs (minimal, soft, glass, bold, compact, playful), id `<kind>/<design>`, with files, strings and a preview fixture.
- ui_kit.create takes `starter` (a starter id of the same kind) to start from a designed starter instead of the scaffold.
- ui_kit.compile takes `inline: true` to also return every compiled file's content in `build.inline` (the live preview).
- ui_kit.translate (added, owner feedback): `POST /api/v1/environments/:env_id/ui-kit/translate`, `ui:write`, audited. `{item, locale, source_locale?, keys?, strings?, ref?, instruction?}`; one `ket.agent.fast` call through `Ket.AI.AgentCall`. A translation that changes ICU arguments, plural/select keys, `{{ name }}` or `%s` placeholders comes back in `rejected`. Nothing is saved.

`ui` is a new permission resource (`read`, `write`, `deploy`), granted like `scripts` in the built-in roles (developer: read/write; project_admin and above: deploy). Scripts may call the read Ops. `$ui_*` events are internal events (02 §3) for analytics and experiments.

## 15. Tests

- **Golden compiles**: an HTML snippet, a Preact TSX item, a React TSX item, an item with `component` imports and a kit, Tailwind output for shadow roots (`:host`, `@property` defaults present), assets with hashed names, a React email in `static` mode (Liquid output) and in `per_message` mode; outputs compared byte for byte for a fixed vendor lock.
- **Budgets and contracts**: an item over budget fails deploy; a banner without a deny action fails; an import outside the allow-list fails; a broken item fails the push with the first error.
- **Lazy-load contract** (Playwright on a fixture page with the SDK, three bound UIs and a strict CSP with a nonce): no `/u/v1/` request before a UI is needed; each item's files fetched once; one runtime download for two Preact UIs; on reload nothing is fetched (immutable cache); a tampered file fails SRI and the built-in UI shows; `intent` prefetches on hover only; the banner shows with no stored consent on first paint + network.
- **Parity**: the default kit and starters render every question type with the same answers as `@ket/ui/survey` (submitted payloads equal); `static` and `per_message` React emails render the same HTML for the fixture recipients.
- **Variants**: users split per the experiment; `$ui_shown` carries the variant; a preview link shows only its version.
- **Android**: `KetUiHost` renders the fixture survey from the same chunks and submits through the bridge (instrumented test with the fake server).
- Screenshot reviews of the UI Kit pages in light and dark (DESIGN.md).

## 16. Performance (design targets; harnesses built, not run)

- Compile of a typical survey item ≤ 1.5 s on the reference runner (cache miss), ≤ 50 ms on a hit; harness `server/bench/ui_kit/compile.exs`.
- First show of a custom survey on a cold cache: one runtime (≤ 6 KB gz) and one item (≤ 12 KB gz) download, render ≤ 50 ms after the files arrive on a mid-range phone profile; harness `bench/ui-kit/first-show.spec.ts`.
- Descriptors add ≤ 1 KB to the bootstrap response for 4 bound UIs.

## 17. Plan-registry, hooks-dts and plan-types

- New id prefixes `uik` (UI item), `uiv` (UI version), `uip` (UI preview link) and the permission resource `ui` are registered in 01 §4.2 and §4.5; new env vars `KET_TAILWIND_BIN`, `KET_UI_VENDOR_DIR` and `KET_UI_COMPILE_CONCURRENCY` in 01 §10.4.
- The hook family `ui.props:<item path>` is built (#377); the `@ket/ui-kit` API is in a `ts nocheck` block; Op names are not hook-shaped, so they stay plain in tables only where they are not built.

## 18. Docs (markdown, R-4)

`docs/guides/ui-kit/` with: overview (kinds, contracts, bindings, fallback), writing UIs in HTML and in TSX, Tailwind and motion in UIs, survey templates and kits (custom input types), React emails (static vs per-message), variants and locales, preview on your site, CSP and SRI on the customer's site, the size budgets, Android webview host, vendoring more packages; reference pages for `ui.json`, `kit.json`, the binding syntax and `@ket/ui-kit`.

**As built (Milestone G, #382).** Guides in `docs/guides/ui-kit/` (README overview with kinds, contracts, the flow, fallback, events and Ops; `html-and-tsx`, `tailwind-and-motion`, `surveys`, `react-emails`, `variants-and-locales`, `preview`, `csp-and-sri`, `budgets`, `android`, `vendoring`, plus `script-props` for the `ui.props` hook), references in `docs/reference/ui-kit/` (`ui-json`, `kit-json`, `bindings` with the descriptor shape, `ui-kit-api` with the SDK side), linked from both docs indexes. TSX and HTML examples are `tsx`/`html` fences; the `ui.props` script example is a checked `ts` block (plan-types); browser SDK fragments are `ts nocheck`. The docs describe what #373–#378 and #381 built. As built (G leftovers): `dashboard.md` (the UI Kit page: items, starters, bindings, editor, preview and checks) and `agent.md` (the `ui_kit` workspace, the dashboard-side tools, proposals, MCP) cover #379 and #380, linked from both the UI Kit README and the guides index.

## 19. Risks and open questions (defaults chosen)

1. **Default runtime** — Preact 11.2.0 with compat, React opt-in per item. Alternative: React everywhere (simpler mental model, ~60 KB more per page).
2. **Git only** — UI sources live only in the repo (no stored mode), per the owner's request. Alternative: a stored mode like #211's for teams that avoid git.
3. **Vendored allow-list** — fixed list plus admin-vendored packages; no esm.sh for UIs (unlike scripts). Alternative: allow esm.sh pinned imports as scripts do.
4. **Budget enforcement** — over budget fails deploy unless the item raises `budget_kb` (up to a hard maximum). Alternative: warning only.
5. **React email default** — `static` (compiled once to Liquid). Alternative: `per_message` by default.
6. **Android** — webview host in v1, opt-in per item (`platforms`). Alternative: web only in v1.
7. **Agent screenshots** — taken in the member's browser (no headless browser in the server image); MCP clients get diagnostics only. Alternative: ship a headless Chromium sidecar.
8. **Shadow DOM default** — `shadow` with constructed stylesheets; `iframe` opt-in. Alternative: iframe by default for full isolation.
