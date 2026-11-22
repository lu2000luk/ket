# @ket/ui

UI components for customer apps (06 §5.3.5). Dashboard components live in `apps/web`.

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
`prefers-color-scheme`. `::part(panel)`, `::part(button)` and `::part(link)` reach inside.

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
