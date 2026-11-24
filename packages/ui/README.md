# @ket/ui

Ket UI shared by the SDKs (roadmap #90) and, later, the dashboard and embeds (#98 copies coss ui into `apps/web` for now). Today it holds the feedback widget of 06 §3.1:

- `@ket/ui/feedback`: `createFeedbackWidget(client, options)`, framework-free (a Shadow DOM host `[data-ket-feedback]`). `client` is anything with `config()` and `send(input)`; `ket.feedback` of `@ket/js` is one (`@ket/js` wires it up as `ket.feedback.open()` and `ket.showReportDialog()`).
- `@ket/ui/feedback/react`: `useFeedbackWidget(client, options)` → `{ open, close, isOpen }` and `<FeedbackButton client options? openWith?>`; the widget module loads on the first open. `@ket/react` binds them to its provider.

```ts
const w = createFeedbackWidget(ket.feedback, { trigger: true, locale: "de", options: ["positive", "negative"] });
await w.open({ kind: "bug", links: { eventId }, metadata: { plan: "pro" } });
await w.open({ mode: "crash", links: { crashId } }); // the crash report dialog: its copy, kind bug, source crash_dialog
```

Widget:

- Fields come from the env's config, read at each open (`GET /i/v1/feedback/config`: kinds, the configured sentiment options of 06 §3.6 in their order with icons, email field, consent text, screenshots); `kinds`/`options` subset or reorder them; the built-in set when the read fails.
- Keyboard and screen readers: `role="dialog"`, `aria-modal`, labelled fields, errors in `role="alert"`, focus moves into the dialog and is trapped there, Esc closes (or leaves mark-up), focus returns to where it was. Default colours meet WCAG 2.2 AA in light and dark (`colorScheme: "light" | "dark" | "auto"`).
- Theming: CSS variables on the host (`theme` option): `--ket-fb-bg`, `--ket-fb-fg`, `--ket-fb-muted`, `--ket-fb-border`, `--ket-fb-accent`, `--ket-fb-accent-fg`, `--ket-fb-error`, `--ket-fb-backdrop`, `--ket-fb-radius`, `--ket-fb-font`, `--ket-fb-z`. `trigger: { label, position }` adds a floating button.
- i18n: bundles en, de, fr, es, it by the primary subtag of `locale` (default `navigator.language`), `strings` overrides any text and kind label.

Screenshots (`captureScreenshot`, lazy; the widget calls it when the user ticks "include a screenshot"): the visible viewport through `modern-screenshot` 4.7.0 (MIT; spike C-S5 was not run, this is the plan's first choice). Before rasterizing, every `[data-ket-mask]` (grey box), `[data-ket-block]` (dark box) and form field (`maskInputs: false` keeps only passwords; `data-ket-unmask` opts a field out, never a password) loses its content in the clone and keeps only its box; `mask` adds a selector; the widget is left out. Encoded as WebP (JPEG where WebP cannot be encoded) ≤ 1600 px wide and ≤ 2 MiB (lower quality, then half size). The user sees a preview, can mark it up (`annotate`: draw, arrow, blur box, which pixelates in big blocks; undo) or remove it.

Size: the widget chunk has a 14 KB gz budget without the screenshot library (`node scripts/ci/sdk-size.mjs`, after `pnpm build`).

Not here: the shadcn registry item of the React version (needs the registry hosting of 06 §5.3.5) and native screenshots (the mobile SDKs).
