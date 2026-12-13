<!-- ket: aliases=compliance/cookie-consent-guide.md -->
# Cookies and consent

How Ket handles consent, and what is still yours to decide. Last reviewed: 2026-11-24. Not legal advice: the
rules differ by country and change; dated claims need checking.

## Purposes

| Purpose | Gates |
|---|---|
| `necessary` (implicit) | flag evaluation without a persistent id, crash capture without identifiers, feedback the user submits, consent records |
| `analytics` | events with a persistent anonymous id, sessions, identification, crash identity |
| `marketing` | messaging, attribution and UTM persistence, outbound destinations marked marketing ("sale/share" under CCPA) |
| `personalization` | behaviour-driven flags and scripts, user store writes from events, satisfaction estimation |
| `replay` | session replay |
| `ai_logging` | storing AI prompts and completions linked to the user (metadata is always kept) |

The server enforces the purposes at the edge, before anything is written: the SDK is never trusted to have
behaved.

## Modes

Set per environment (Op `consent_configs.update`), with a per-region override map:

- `opt_in`: nothing beyond `necessary` until the user grants a purpose.
- `opt_out`: everything granted until denied.
- `cookieless`: nothing stored on the device; analytics events get a daily-rotating server-derived id, other
  purposes stay denied. **Cookieless reduces, it does not remove, the need for consent**: ePrivacy Art 5(3) and
  the EDPB's reading cover more than cookies (pixels, URL and IP-based tracking). Ask your counsel.
- `auto` (default): by the visitor's region. EEA, Switzerland, the UK and Brazil get `opt_in`, everything else
  `opt_out`. No region defaults to cookieless.

UK: the Data (Use and Access) Act 2025 adds an exemption for low-risk analytics cookies with clear information
and an easy objection route; you may switch GB to `opt_out` for analytics once the exemption applies to you.

## Signals

- **Global Privacy Control** (`Sec-GPC: 1`) is honoured by default as a denial of `marketing` (sale/share under
  CCPA and several US state laws).
- **IAB TCF** (planned): the SDK will read `__tcfapi` and map TCF purposes 1, 7, 8, 9, 10 to Ket purposes.
- **Google Consent Mode v2** (planned): the SDK will mirror `analytics_storage` and `ad_storage`.

## Banner

`@ket/consent-banner` (planned; custom element plus a React wrapper) follows the CNIL/EDPB/ICO guidance pattern: "Reject
all" on the first layer with the same weight as "Accept all", no pre-ticked purposes, a granular second layer and
a persistent "Privacy settings" link, and re-prompts when your `policyVersion` changes. Until it ships, build
your banner with these rules and pass the choice to the SDK (`optIn` / `optOut`).

## Proof

Every choice becomes a consent record (purposes, policy and banner version, source, GPC/TCF strings), kept for 5
years by default (`consent_records` retention). After an erasure the proof is kept pseudonymised.

## Your part

Write the banner texts and the cookie/storage list of your app, pick the mode per region with counsel, and list
Ket's storage in your cookie policy: the anonymous id and the consent decision (`localStorage` or a first-party
cookie, per the SDK's `persistence`).
