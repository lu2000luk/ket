# @ket/ui

Ket UI shared by the SDKs (roadmap #90) and, later, the dashboard and embeds (#98 copies coss ui into `apps/web` for now). It holds the feedback widget of 06 §3.1 and the cookie consent banner for customer apps (06 §5.3.5):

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
- Look (`look` option, and the env's look from the dashboard's widget studio, served in the config): `scheme`; `accent`, `background` (`#rrggbb`) and `contrast` (0–100), from which every color is derived in OKLCH with the WCAG minimums held (`derive`, the same rules as the dashboard's themes); `radius`, `font`, `z`; `branding: false` hides the "Powered by Ket" line; `vars` (any CSS variable); `trigger: { position, x, y, label, icon, size }` (`label: ""` is icon-only); `strings` by locale. The code's `look` wins over the env's field by field, and `theme`/`strings`/`colorScheme` win over both. The floating trigger shows once the config was read, so a dashboard change applies without a redeploy.

Screenshots (`captureScreenshot`, lazy; the widget calls it when the user ticks "include a screenshot"): the visible viewport through `modern-screenshot` 4.7.0 (MIT; spike C-S5 was not run, this is the plan's first choice). Before rasterizing, every `[data-ket-mask]` (grey box), `[data-ket-block]` (dark box) and form field (`maskInputs: false` keeps only passwords; `data-ket-unmask` opts a field out, never a password) loses its content in the clone and keeps only its box; `mask` adds a selector; the widget is left out. Encoded as WebP (JPEG where WebP cannot be encoded) ≤ 1600 px wide and ≤ 2 MiB (lower quality, then half size). The user sees a preview, can mark it up (`annotate`: draw, arrow, blur box, which pixelates in big blocks; undo) or remove it.

Size: the widget chunk has a 14 KB gz budget without the screenshot library (`node scripts/ci/sdk-size.mjs`, after `pnpm build`).

Not here: the shadcn registry item of the React version (needs the registry hosting of 06 §5.3.5) and native screenshots (the mobile SDKs).

## Survey renderer

`@ket/ui/survey`: `createSurvey(survey, client, options)` renders one survey (the SDK form `/f/v1/evaluate` serves under `surveys`, 06 §3.5) in a Shadow DOM card (`[data-ket-survey]`): floating in a corner (`position`, default the look's trigger corner) or `inline` in a container. One question per step with a progress bar, Back and Next; the question's `logic` rules pick the next one (`path`, `nextIndex`, the server's `Ket.Feedback.Surveys.path/2` rules) and the last step on the path sends `client.submit(survey, answers)` (`answers` only for questions on the path; `"<id>.other"` holds an Other choice's text). Scores are radio groups (numbers, or stars for `rating` with `display: "stars"`; a pointer click on a score moves on, arrow keys only select), choices radios or checkboxes with Other and an exclusive None, open text a textarea. Esc or × dismisses a floating survey (`onClose(answered)`). It takes the feedback widget's look and variables (`envLook`, `look`, `theme`, `colorScheme`) and bundles en, de, fr, es, it (`strings` overrides). `@ket/js` wires it as `ket.surveys`; the dashboard uses it for the live preview and "Take test survey".

## Data request form

`@ket/ui/dsr`: `createDataRequestForm({ url, … })` shows a published data request form (docs/guides/data-request-form.md)
in a Shadow DOM: in `container`, or as a dialog that `trigger` elements or `open()` open. The page's origin must be in
the form's `protection.allowed_origins`.

```ts
import { createDataRequestForm } from "@ket/ui/dsr";

const form = createDataRequestForm({
  url: "https://ket.example.com/p/v1/dsr/acme/shop/privacy",
  trigger: "#privacy-request",
  userToken: () => fetch("/api/ket-token").then((r) => r.text()),
  type: "erase",
  onSubmit: ({ status }) => console.log(status), // "check_email" or "received"
});
form.open();
```

- `@ket/ui/dsr/react`: `<DataRequestForm>` in place and `<DataRequestButton requestType onRequest>` for the dialog, with
  the same options as props.
- `src/dsr/embed.ts` is the script `<ket>/p/v1/dsr/widget.js` of the `<script>` snippets (`data-form`, `data-trigger`,
  `data-locale`, `data-type`); `window.KetDataRequest.create` is the function above.
- The fields come as HTML and CSS from the server, which renders the hosted page with the same code, so the two never
  differ. The text of the form is in its language, with English where one is missing.
- Look: the form's theme; `look` overrides `scheme`, `accent`, `background`, `contrast`, `radius` and `font`.
- `pnpm --filter @ket/ui dsr` builds the script and the page's files into `server/priv/static/dsr`; run it after a change
  in `src/dsr` (a test fails when they are stale).

## Cookie consent banner

`<ket-consent-banner>`: a vanilla custom element (Shadow DOM, CSS variables, no framework) that asks the
visitor and records the decision through `ket.consent.set` (a `$consent` proof record, 06 §5.3.2).

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
// lazy: load the banner only when it has to ask
await ket.consent.ready;
if (ket.consent.needsPrompt) {
  await import("@ket/ui/consent-banner");
  const el = document.createElement("ket-consent-banner");
  el.ket = ket;
  document.body.append(el);
}
```

It shows itself when `ket.consent.needsPrompt` is true (no decision yet, the policy version changed, or the
decision is older than `reprompt_days`), and only where the env's banner config says so (`show_only_opt_in`).
Texts, purposes, layout (`bar`, `box`, `modal`) and links come from the env (`consent_configs.update`
`banner`, served by `GET /f/v1/bootstrap`); attributes override: `layout`, `locale`, `force` (show even with a
decision), `settings-link="off"` (no floating "Privacy settings" button; call `ket.consent.showSettings()`
from your own footer link instead).

Built-in dark-pattern guards: "Reject all" sits on the first layer with the same weight as "Accept all", no
purpose is pre-ticked, a granular second layer, and a re-open link so withdrawing is as easy as giving.
Accessibility: `role="dialog"` labelled by its title, focus moves in and back, the modal layout traps focus,
`Escape` leaves the settings layer, every control works from the keyboard, `prefers-reduced-motion` is
honoured.

Theming: CSS variables on the element (`--ket-banner-bg`, `-fg`, `-muted`, `-border`, `-accent`,
`-accent-fg`, `-radius`, `-font`, `-shadow`, `-z`, `-max-width`); light and dark defaults follow
`prefers-color-scheme`. The env's look from the dashboard's widget studio (`banner.look` of the bootstrap: scheme, the
three color inputs, radius, font, z-index, variables) applies under those variables and under `config.look`. `::part(panel)`, `::part(button)` and `::part(link)` reach inside.

Every change is dispatched as `ket:consent` on `window` (by `@ket/js`), so other tags can follow it:

```js
window.addEventListener("ket:consent", (e) => {
  if (e.detail.marketing === "granted") loadAdsTag();
});
// Google Consent Mode v2: init(..., { consent: { googleConsentMode: true } }) mirrors every decision
```

### React

```tsx
import { KetConsentBanner } from "@ket/ui/consent-banner/react";

<KetConsentBanner ket={ket} layout="box" />
```

### shadcn registry

Every Ket install serves `https://<ket-host>/r/consent-banner.json` (the same file is
`registry/consent-banner.json` here), so `npx shadcn add https://<ket-host>/r/consent-banner.json` copies an
editable Tailwind version into your app. Regenerate both copies after changing `registry/consent-banner.tsx`:
`pnpm --filter @ket/ui registry` (the test fails when they are stale).
