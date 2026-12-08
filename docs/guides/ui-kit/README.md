# UI Kit: your own end-user UIs

Replace the UIs Ket shows to your app's users (surveys, the consent banner, the feedback widget, the crash report
dialog, in-app messages) and your email bodies with your own, written as an HTML snippet or in React (TSX). Sources
live in the project's git repo, the Ket server compiles them, and the SDK downloads a UI and its files only when it
is about to show. Plan: `docs/plan/19-ui-kit.md` (R-38).

Guides:

- [The UI Kit page](dashboard.md): items, starters, bindings, the editor, the live preview and its checks
- [Building UIs with the agent](agent.md): the `ui_kit` workspace, its preview tools and proposals
- [Writing UIs in HTML and TSX](html-and-tsx.md): the item layout, entries, components, assets, the HTML binder
- [Tailwind and motion](tailwind-and-motion.md): utility CSS, the look tokens, motion presets, `motion`
- [Survey templates and input kits](surveys.md): templates, kits, custom question types
- [React emails](react-emails.md): `templates/<key>/email.tsx`, `static` and `per_message`
- [Variants and locales](variants-and-locales.md): A/B variants bound to a flag or experiment, strings per locale
- [Script-driven props](script-props.md): the `ui.props` hook
- [Preview on your site](preview.md): preview links and the bookmarklet
- [CSP and SRI on your site](csp-and-sri.md): what your Content-Security-Policy needs
- [Size budgets](budgets.md): per-kind limits and the shared runtimes
- [Android webview host](android.md): `KetUiHost` in the Kotlin SDK
- [Vendoring more packages](vendoring.md): the library allow-list and ui_kit.vendor_add

References: [`ui.json`](../../reference/ui-kit/ui-json.md), [`kit.json`](../../reference/ui-kit/kit-json.md),
[bindings](../../reference/ui-kit/bindings.md), [`@ket/ui-kit`](../../reference/ui-kit/ui-kit-api.md).

## Kinds and their contracts

A **UI item** is one directory in the repo, `ui/<kind>/<name>/`, compiled into one browser module (an email is one
template, `templates/<key>/email.tsx`). Each kind has a fixed contract: the props it receives, the actions it may
call, and the built-in UI that shows when the custom one cannot.

| Kind | Replaces | Props | Actions | Fallback |
|---|---|---|---|---|
| `survey` | the survey renderer | `survey`, `step`, `answers`, `kit`, `error` | `answer(id, value)`, `next()`, `back()`, `submit()`, `dismiss()` | `@ket/ui/survey` |
| `survey_kit` | a survey's inputs | per input `KitInputProps` | `onChange(value)`, `onCommit()` | the built-in inputs |
| `consent_banner` | `<ket-consent-banner>` | `purposes`, `links` | `grantAll()`, `denyAll()`, `save(granted)`, `openPreferences()`, `dismiss()` | `<ket-consent-banner>` |
| `feedback_widget` | the feedback widget | `config`, `kind`, `sentiment`, `message`, `email`, `title`, `subtitle` | `submit({kind, text, sentiment?, email?, screenshot?})`, `captureScreenshot({mask})`, `close()` | `@ket/ui` feedback widget |
| `crash_dialog` | the crash report dialog | `crashId`, `summary` | `submit({text, email?})`, `close()` | the built-in dialog |
| `in_app` | an in-app message layout | `message` (`id`, `key`, `kind`, `content`, `variant`) | `click(i)`, `dismiss()`, `track(name, props)` | the in-app renderer |
| `component` | — | its own | — | — (imported as `@ui/<name>`, never shown alone) |
| `email` | an email template body | the template variables | — | — (a failed compile refuses the push) |

Every web kind also receives `look` (the env's look tokens), `strings` (the chosen locale's strings), `env`
(`locale`, `dir`, `scheme`, `reducedMotion`, `device`, `platform`) and `ket.track(name, props)`. Actions are the
only way out: a UI never calls Ket endpoints itself, so validation, consent rules and rate limits stay in the SDK
and the server.

What the actions do:

- `consent_banner`: the actions go to `ket.consent`; the decision is recorded with source `banner`. A banner
  without a reachable `denyAll` does not compile (`consent_reject_missing`).
- `feedback_widget`: `ket.feedback.open()` shows it; with `options.ui` the built-in floating trigger opens it too,
  and hovering the trigger prefetches it. `submit` sends through `ket.feedback.send` with source `widget`; a failed
  submit keeps the widget open. `captureScreenshot` redacts like the built-in widget and leaves out Ket's own UIs.
- `crash_dialog`: `ket.showReportDialog()` and the automatic dialog after an unhandled crash. `submit` sends kind
  `bug`, source `crash_dialog`, linked to the crash.
- `in_app`: `click(i)` runs button `i`'s action (url, event, dismiss) and sends `$message_clicked`; `dismiss()`
  sends `$message_dismissed`; `$message_shown` is sent whichever UI shows.
- `survey`: `next()` submits after the last question on the logic path; answers go out as a `ket.feedback` item
  with source `survey`, the same payload as the built-in renderer.

## The flow

1. **Write** the item in the repo, on any branch: by `git push`, or with the Ops ui_kit.create (a scaffold that
   follows the kind's contract, TSX or HTML), ui_kit.update_files and ui_kit.duplicate, which commit for you.
2. **Push checks** run on every branch: the manifest, the entry, the import allow-list, the HTML rules, the
   compile, the kind contract. A broken item refuses the ref update with its first error, e.g.
   `ui invalid: ui/survey/calm-nps/index.tsx:12: …`. ui_kit.compile compiles unsaved files without committing.
3. **Deploy**: the env runs what `refs/ket/deployed/<env>` holds, like scripts. A push to `env/staging` changes
   staging's UIs; production keeps its version until its own deploy. In a protected env (`require_approval` lists
   `ui:deploy` or `scripts:deploy`, or the pusher lacks `ui:deploy`) the push becomes a deploy request.
4. **Bind**: ui_kit.bind `{env_id, slot, item, variants?}` says which item serves a slot in the env (see
   [bindings](../../reference/ui-kit/bindings.md)). ui_kit.unbind returns the slot to the built-in UI. Binding
   needs `ui:deploy` and is approval-gated in protected envs.
5. **Show**: init the SDK with `ui: true`. The boot payload carries a small descriptor per bound slot; files
   download only when the UI is about to show.

```ts
import { init } from "@ket/js";

declare const cspNonce: string, message: string;
declare function showBuiltIn(): void;

const ket = init("ket_pk_…", { host: "https://ket.example.com", ui: true, nonce: cspNonce });
await ket.ui.ready();
ket.ui.descriptor("consent_banner");   // null: the built-in banner shows
await ket.ui.show("in_app:welcome", { props: { message }, fallback: () => showBuiltIn() });
```

A bound consent banner shows by itself while `ket.consent.needsPrompt` (`ui: { auto: false }` turns that off);
surveys, the feedback widget, the crash dialog and in-app messages use their bound UI on their usual SDK paths.
React apps can render a slot in place with `<KetUi slot="survey:srv_…" fallback={<Builtin />} />` or
`useKetUi(slot)` from `@ket/react`.

## Fallback

The built-in UI of the kind shows when no UI is bound, when `options.ui` is off, and when a custom UI fails: its
files fail to load or fail their SRI check, it throws while rendering, or it does not mount within
`ui.timeoutMs` (3 s). The SDK then sends `$ui_failed` with `$ui_reason`. The consent banner always falls back, so
consent can always be asked.

## Events and stats

The SDK sends `$ui_shown` (with `$ui_load_ms`), `$ui_action` (the action name), `$ui_dismissed` and `$ui_failed`,
each with `$ui_id`, `$ui_version`, `$ui_variant`, `$ui_slot` and `$ui_kind`. ui_kit.stats shows shown, actions,
dismissals, failures by reason and load time per item, version and variant. A preview link sends no events.

## Ops

Every UI Kit feature is an Op (REST, MCP, scripts, the agent):

| Op | Permission | |
|---|---|---|
| ui_kit.list, ui_kit.get, ui_kit.files, ui_kit.history, ui_kit.diff | `ui:read` | items, versions per env, bindings; files at a ref; commits; diffs between refs or versions |
| ui_kit.create, ui_kit.update_files, ui_kit.duplicate, ui_kit.delete | `ui:write` | commit on a branch (delete refuses an item bound in any env) |
| ui_kit.compile | `ui:read` | compile a working set or a ref: diagnostics, sizes, the build |
| ui_kit.bind, ui_kit.unbind, ui_kit.bindings | `ui:deploy` (bindings: `ui:read`) | slots, audited, approval-gated in protected envs |
| ui_kit.preview_link, ui_kit.revoke_preview_link, ui_kit.preview_links | `ui:write` (list: `ui:read`) | [preview on your site](preview.md) |
| ui_kit.preview_files | `ui:read` | descriptors and a one-hour file path for dashboard previews |
| ui_kit.props | `ui:read` | the props a slot's UI gets for a context, its `ui.props` hook included |
| ui_kit.stats | `ui:read` | `$ui_*` metrics |
| ui_kit.vendor_list | `ui:read` | the library allow-list with versions and licences |
| ui_kit.vendor_add | `instance:admin` | [vendor a package](vendoring.md) |

Developers get `ui:read` and `ui:write`; project admins and above also get `ui:deploy`.
