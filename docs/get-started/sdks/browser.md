# Browser (`@ket/js`)

```sh
npm i @ket/js
```

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
```

Call `init` once, as early as the page allows. It loads the parts it needs (autocapture, crashes, the feedback
widget) as separate chunks, so the first load stays small.

## Events and users

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });

ket.track("checkout_started", { cart_value: 42 });

// on sign-in: links the anonymous visitor to your user id; the token makes it verified
ket.identify("u_42", { plan: "pro" }, undefined, { userToken: "…" });
ket.group("company", "acme", { tier: "gold" });

// on sign-out: a new anonymous id and session
ket.reset();
```

Every visitor gets an anonymous id and a session shared across tabs. Events wait in IndexedDB (or
`localStorage`) and go out in batches, so a closed tab or an offline phone loses nothing. Super properties
(`ket.register({ app: "web" })`) are added to every event.

## Autocapture

On by default: page views and page leaves (also in single-page apps), clicks on links and buttons, form submits
(field names, never values), rage and dead clicks, outbound links, downloads, scroll depth and web vitals. Pass
`autocapture: false` to turn it all off, or an object to turn single parts off. Mark elements with
`data-ket-no-capture` to leave them out and `data-ket-mask` to mask their text.

## Flags

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });

const on = ket.flags.isEnabled("new-checkout");
const size = ket.flags.getValue("button-size", "medium");
```

The browser receives the flags marked visible to client SDKs, evaluated by Ket for the current user, and keeps them
current over a stream. Values are cached, so a reload starts with the last known values; pass `bootstrap` with
values your server rendered to start without waiting.

## Consent

`consent: "auto"` (the default) asks Ket which mode applies to the visitor's region and holds events until the
visitor decides where consent is required. Your banner records the decision:

```ts
import { init } from "@ket/js";

const ket = init("ket_pk_…", { host: "https://ket.example.com" });
ket.consent.set({ analytics: true, marketing: false }, { source: "banner" });
```

`cookieless: true` stores nothing in the browser at all. [Consent and cookies](../../admin/consent.md) has the
modes, regions, Google Consent Mode and the banner Ket can show for you.

## Crashes and feedback

Uncaught errors and unhandled rejections are reported with breadcrumbs (clicks, navigation, network calls without
bodies). Report your own with `ket.captureException(err)`. Upload source maps with
`ket sourcemaps upload ./dist --release <version>` so stack traces show your source.
`ket.feedback.open()` shows the feedback widget; `feedback: { widget: { trigger: true } }` adds its floating
button.

## Tracing

Page loads, route changes, requests and web vitals become traces once you switch tracing on for the environment; no
code change is needed. See [Tracing](opentelemetry.md#browser).

## More

The [package README](../../../packages/sdk-js/README.md) documents every option: queue and retry rules, sampling,
the AI interaction helpers (`@ket/js/ai`), computed values and the plugin API.
