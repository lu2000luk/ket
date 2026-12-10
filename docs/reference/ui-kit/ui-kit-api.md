# `@ket/ui-kit`

The kit runtime and types every UI Kit item compiles against. At compile time the server writes it into each
compile directory (source: `server/priv/ui_kit/ket-ui-kit`); in the browser it is part of the shared runtime chunk
(≤ 4 KB gzip), so items never bundle their own copy.

| Entry | |
|---|---|
| `@ket/ui-kit` (also `/runtime`) | the types below, `KitInput`, `htmlUi`, `kit`, `mountUi`, the motion presets, the binder |
| `@ket/ui-kit/email` | the Liquid helpers of React emails: `V`, `If`, `Each`, `v` ([guide](../../guides/ui-kit/react-emails.md)) |

## Props per kind

```ts
// @ket/ui-kit types, abridged (server/priv/ui_kit/ket-ui-kit/index.d.ts)
import type { FeedbackConfig, ServedMessage, ServedSurvey, SurveyKit } from "@ket/ui-kit";

interface UiBase<S extends Record<string, string> = Record<string, string>> {
  look: LookTokens; strings: S; env: UiEnv;
  ket: { track(name: string, props?: Record<string, unknown>): void };
}
interface UiEnv {
  locale: string; dir: "ltr" | "rtl"; scheme: "light" | "dark"; reducedMotion: boolean;
  device: "mobile" | "tablet" | "desktop"; platform: "web" | "android";
}
interface LookTokens {
  scheme: "light" | "dark"; accent: string; accentFg: string; surface: string; fg: string; muted: string;
  border: string; line: string; error: string; radius: number; font: string;
}

interface SurveyUiProps extends UiBase {
  survey: ServedSurvey; step: number; answers: Record<string, unknown>; kit: SurveyKit;
  actions: { answer(id: string, value: unknown): void; next(): void; back(): void; submit(): Promise<void>; dismiss(): void };
}
interface ConsentUiProps extends UiBase {
  purposes: ReadonlyArray<{ key: string; label: string; required: boolean; granted: boolean | null }>;
  links: { policy?: string };
  actions: { grantAll(): Promise<void>; denyAll(): Promise<void>; save(granted: string[]): Promise<void>; openPreferences(): void };
}
interface FeedbackUiProps extends UiBase {
  config: FeedbackConfig; // kinds, sentiment, email, screenshots
  actions: {
    submit(item: { kind: string; text: string; sentiment?: string; email?: string; screenshot?: Blob }): Promise<void>;
    captureScreenshot(opts?: { mask?: string }): Promise<Blob>;
    close(): void;
  };
}
interface CrashDialogUiProps extends UiBase {
  crashId: string; summary: string;
  actions: { submit(r: { text: string; email?: string }): Promise<void>; close(): void };
}
interface InAppUiProps extends UiBase {
  message: ServedMessage;
  actions: { click(i: number): void; dismiss(): void; track(name: string, props?: Record<string, unknown>): void };
}
```

`ServedSurvey` has `id`, `key` and `questions`; a `ServedQuestion` has `id`, `type` (a built-in type or
`custom:<name>`), `prompt`, `required`, and per type `scale`, `low_label`, `high_label`, `choices`, `other`, `none`,
`display`, `placeholder`, `settings` and `value_schema`.

## KitInputProps

```ts
// @ket/ui-kit types, abridged
import type { LookTokens, ServedQuestion, SurveyKit, UiEnv } from "@ket/ui-kit";

interface KitInputProps<T = unknown> {
  question: ServedQuestion;
  value: T | undefined;
  onChange(v: T): void;
  onCommit(): void;
  error?: string;
  ids: { label: string; description: string; error: string };
  other: { value: string | undefined; onChange(text: string): void }; // "<id>.other" of choice questions
  look: LookTokens; strings: Record<string, string>; env: UiEnv; kit?: SurveyKit;
}
```

## Functions

| Function | |
|---|---|
| `KitInput({question, ...})` | renders the kit input of `question`; `value`, `onChange`, `onCommit` and the kit default to the survey on screen |
| `kitProps(p)` | the full `KitInputProps` for a question (for your own wrappers) |
| `mountKitInput(el, p, mount?)` | mounts a kit input into a DOM element; returns `{update, unmount}` |
| `kit(inputs, custom?, mount?)` | builds a `SurveyKit` (the compiler generates the call from `kit.json`) |
| `htmlUi(html, behaviours?)` | an HTML snippet UI (generated from `index.html`) |
| `bindHtml(root, html, props)` | the HTML binder; returns `update(props)` |
| `get(scope, path)`, `test(expr, scope)` | the binder's path lookup and expression grammar |
| `animate(el, preset, out?, reduced?)`, `presets` | the motion presets |
| `lookCss(look, selector)` | the `--ket-*` custom properties of a look |
| `mountUi(ui, options)` | mounts a UI (used by the SDK loader, the Android shell and previews) |

`mountUi` options: `target`, `sandbox` (`shadow` or `none`), `css`, `look` (`{light, dark, scheme, radius, font}`),
`strings`, `env`, `props`, `actions`, `track`, `modal`, `motion` (`{enter, exit}`) and `id`; it returns
`{root, update(props), unmount()}`.

The full declaration file is `server/priv/ui_kit/ket-ui-kit/index.d.ts`; the compiler type-checks TSX items
against it.

## SDK side (`@ket/js`, `@ket/react`)

| API | |
|---|---|
| `init(pk, {ui, nonce})` | `ui: true` or `{auto, timeoutMs, propsTimeoutMs}`; `nonce` goes on the modulepreload links |
| `ket.ui.ready()` | resolves once the descriptors arrived (or failed) |
| `ket.ui.descriptor(slot)` | the slot's descriptor (`survey:srv_…` falls back to `survey`) or null |
| `ket.ui.show(slot, {props, actions, fallback, target, closeOn, descriptor})` | mounts the custom UI or calls `fallback`; returns `{custom, update(props), close()}` |
| `ket.ui.prefetch(slot)`, `ket.ui.eligible(slot)`, `ket.ui.intent(el, slot)` | download ahead (once, immutable) |
| `ket.ui.load(descriptor)` | imports a descriptor's module (a survey kit) |
| `ket.ui.refresh()` | fetches the descriptors again (after `identify`) |
| `<KetUi slot props actions closeOn fallback className />`, `useKetUi(slot)` | React: render a slot in place |
