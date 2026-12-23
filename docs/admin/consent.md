<!-- ket: aliases=guides/consent.md -->
# Consent and cookies

How Ket asks for, records and enforces end-user consent (plan: `docs/plan/06-crash-feedback-compliance.md`
§5.3). You, the self-hoster, are the controller for your app's users: Ket gives you the controls, the legal
decisions stay yours.

## Purposes

| Purpose | What it gates |
|---|---|
| `necessary` (implicit) | flag evaluation without a persistent id, crash capture without identifiers, feedback the user submits, consent records |
| `analytics` | events with a persistent anonymous id, sessions, identification, crash identity |
| `marketing` | campaign attribution (`utm_*`, click ids), outbound destinations marked marketing; "sale or sharing" under CCPA |
| `personalization` | behaviour-driven flags and scripts, user KV writes from events |
| `replay` | session replay |
| `ai_logging` | storing AI prompt and response bodies linked to the user (metadata is always kept) |

Every event carries a 16-bit consent mask; the edge re-checks it before anything is stored
(`enforcement: strict`, the default), so a misbehaving client cannot store more than the user allowed.

## Modes and regions

`consent_configs.update` (dashboard: Compliance → Consent) sets the env's mode:

- `auto` (default): the mode of the visitor's region, resolved at the edge from the IP (bundled DB-IP Lite, or
  a trusted proxy's country header). EEA, CH, GB and BR are `opt_in`; everything else `opt_out`; an unknown
  region is `opt_in`. Override single regions with `region_overrides`, e.g. `{"GB": "opt_out"}` for the UK
  DUAA analytics exemption, or `{"NL": "cookieless"}`.
- `opt_in`: nothing beyond `necessary` until the user grants a purpose. The browser SDK holds up to 100 events in
  memory for 30 s and sends them if the user grants analytics in time.
- `opt_out`: everything until the user objects.
- `cookieless`: nothing is stored on the device; analytics events get a daily id the edge derives from the IP,
  user agent and host with a salt that is deleted after 48 hours. No cross-day users, no identify, no user
  properties. Cookieless is **not automatically consent-free** under ePrivacy Art 5(3) as the EDPB reads it:
  get legal advice before using it to skip a banner.

The SDK learns the mode from `GET /f/v1/bootstrap` (`consent_region`, `consent_mode`, `gpc`, `banner`). A server
render can fetch it with a `ket_sk_` key and `?region=DE` and pass it to the browser as
`consent: { bootstrap }`.

## The browser SDK

```ts
import { init } from "@ket/js";

declare const host: string;

const ket = init("ket_pk_…", { host, consent: { policyVersion: "2026-03", googleConsentMode: true } });
await ket.consent.ready;            // the region's mode is known
ket.consent.region;                 // "DE"
ket.consent.mode;                   // "opt_in"
ket.consent.needsPrompt;            // no valid decision: show the banner
ket.consent.set({ analytics: true, marketing: false }, { source: "banner" });
ket.consent.grantAll(); ket.consent.denyAll();
ket.consent.get();                  // { analytics: "granted", marketing: "denied", … }
ket.consent.onChange((s) => console.log(s)); // also `ket:consent` on window
ket.consent.showSettings();         // re-opens the banner's settings layer
await ket.forgetMe();               // calls your onForgetMe (file the erasure from your backend), wipes locally
```

Options (`consent: {…}`): `mode`, `respectGPC` (default true: Global Privacy Control denies marketing),
`respectDNT` (default false), `tcf` (read an IAB TCF v2 CMP: purposes 1+8/9 → analytics, 1+7 → marketing,
1+10 → personalization), `googleConsentMode` (mirror decisions to `gtag('consent', 'update', …)`),
`persistence` (`localStorage`, `cookie` or `memory` for the decision itself), `policyVersion` and
`repromptDays` (a decision for another policy version, or older than this, asks again; default 365 or the
banner config's). Publishing a [privacy or cookie policy](../guides/legal-documents.md#publish-a-policy) can set the
banner's policy version and link.

Revoking analytics deletes what it allowed at once: held and queued events, the session, the flags cache and the
identity (a new anonymous id, no app user). `optIn()` / `optOut()` remain as grant-all / deny-all.

## The banner

`@ket/ui/consent-banner` registers `<ket-consent-banner>` (Shadow DOM, CSS variables, no framework); a React
wrapper is `@ket/ui/consent-banner/react`, and every install serves an editable Tailwind version as a shadcn
registry item: `npx shadcn add https://<ket-host>/r/consent-banner.json`. Texts per locale, purposes, layout
(`bar`, `box`, `modal`), links, "show only where opt-in applies", the policy version and the re-prompt interval
come from the env's `banner` config. Its guards follow the CNIL / EDPB / ICO guidance: "Reject all" on the first
layer with the same weight as "Accept all", nothing pre-ticked, a granular settings layer, and a persistent
"Privacy settings" button so withdrawing is as easy as giving.

Other tags follow decisions through the DOM event:

```js
window.addEventListener("ket:consent", (e) => {
  if (e.detail.marketing === "granted") loadAdsTag();
});
```

GTM users turn on `googleConsentMode` and keep their tags' consent checks.

## Proof of consent

Every decision sends a `$consent` record, even while analytics is denied. The edge keeps only the record fields
(purposes, policy and banner versions, source, GPC, TCF string) and stamps the region and mode it applied; it is
stored in `consent_records` for 5 years (pseudonymized, not deleted, when the user is erased). Read it with
`consent_records.list` (filters: time, user, source, region; ids are masked without `pii:read`).

A request not to sell or share data ([data request forms](../guides/data-request-form.md), `dsr.create` with type
`opt_out_sale`) adds a record with source `dsr` that denies marketing, and the edge denies marketing for that person
from then on, whatever the SDK sends, until the request is withdrawn.

## Backends

Server SDKs send the user's recorded consent per event (`consent: { analytics: true, … }` in `@ket/js/node`,
`Capture.Consent` in Go, `Capture.consent` on the JVM, `consent:` in Elixir) and record a decision taken in your
own UI with `setConsent`. Without a per-event `consent`, server-key events under `auto` keep analytics only (no
region is known for a backend).
