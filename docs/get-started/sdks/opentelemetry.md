# Tracing and OpenTelemetry

Ket takes OpenTelemetry traces and logs at `/otlp/v1/traces` and `/otlp/v1/logs`. Any OpenTelemetry SDK or
Collector can send there with a Ket key in the `Authorization` header; the packages on this page do the setup in
one call and read the environment's tracing settings (on or off, sample rate, what each platform records) from Ket:
the environment's settings → **Observability** → **SDK tracing**, or `tracing_settings.update`. The
[OpenTelemetry guide](../../guides/opentelemetry.md) covers the endpoints, limits and Collector setup.

## The switch in Ket

Browser and mobile tracing are off until you turn them on for the environment. No release is needed: SDKs that are already
installed start on their next load.

```sh
curl -X PATCH "$KET_URL/api/v1/environments/$ENV_ID/tracing-settings" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"enabled": true, "sample": 0.1, "propagate_origins": ["self", "https://api.example.com"]}'
```

| Setting | Default | |
|---|---|---|
| `enabled` | off | the one-call server packages also stay quiet while it is off |
| `sample` | 1 | the share of sessions traced; 0.1 suits a busy site. A session is traced whole or not at all |
| `propagate_origins` | your own site (`self`) | [where requests carry the trace](#follow-a-request-to-your-server); up to 50 |
| `browser`, `mobile` | see below | what is recorded |
| `event_trace_ids` | on | events tracked during a span carry `$trace_id` and `$span_id`, so you can go from an event to its trace |

One app can opt out in code with `tracing: false`, which wins over the switch.

Tracing waits for consent: without the `analytics` purpose the browser SDK records no spans, and drops waiting ones when consent
is withdrawn ([Consent](../../admin/consent.md)).

## Browser

[`@ket/js`](browser.md) contains the tracer and loads it only when the switch is on.

| Part | Records | Default |
|---|---|---|
| `page_load` | the first load with its phases | on |
| `routes` | page changes in single-page apps | on |
| `fetch`, `xhr` | requests, without headers and bodies | on |
| `vitals` | LCP, INP, CLS, FCP, TTFB | on |
| `interactions` | slow clicks and key presses | off |
| `long_tasks` | code that blocks the page | off |
| `resources` | scripts, styles and images of the first load, at most 50 | off |

A page records at most 300 spans. Turn parts off for one app, or name its service:

```ts
import { init } from "@ket/js";

init("ket_pk_…", {
  host: "https://ket.example.com",
  tracing: { service: "shop-web", interactions: false },
});
```

Measure your own code:

```ts
import { withSpan } from "@ket/js/tracing";

const total = withSpan("cart.total", (span) => {
  span.setAttribute("items", 3);
  return 59.7;
});
```

### Follow a request to your server

For origins in `propagate_origins` the browser adds a `traceparent` header, and your server's spans join the browser's trace.
Write them as `self`, `https://api.example.com` or `https://*.example.com`.

An API on another origin must allow that header, or the browser blocks the request:

```http
Access-Control-Allow-Headers: content-type, authorization, traceparent
```

Change the API first and add its origin to the setting afterwards. Never add origins that are not yours.

## Servers

Each takes the environment's secret key and Ket's URL, as options or as `KET_SECRET_KEY` and `KET_HOST`. They
instrument the common libraries of their platform and send traces and logs; `OTEL_*` variables you set win. A server
follows the sampling decision of the request it answers, and uses the environment's `sample` for traces it starts.

| Platform | Package | Setup |
|---|---|---|
| Node | `@ket/otel` (npm) | `node --import @ket/otel/register app.js`, or `initTracing({ key, host })` first thing |
| Python | `ket-otel` (PyPI) | `ket-otel-instrument python app.py`, or `ket_otel.init(key=…, host=…)` |
| Ruby | `ket-otel` (gem) | `KetOtel.configure(key: ENV["KET_SECRET_KEY"], host: "https://ket.example.com")` |
| PHP | `ket/otel` (Composer) | loaded by Composer's autoload when `KET_SECRET_KEY` and `KET_HOST` are set |
| .NET | `Ket.OpenTelemetry` (NuGet) | `builder.Services.AddKetTracing(o => { o.Key = "ket_sk_…"; o.Host = "https://ket.example.com"; })` |
| Go | `ket.dev/go/otel` | the one-call setup of the [Go SDK](go.md)'s module |
| Java and Kotlin | `dev.ket:ket-otel-extension` | `java -javaagent:opentelemetry-javaagent.jar -Dotel.javaagent.extensions=ket-otel-extension.jar -Dket.key=ket_sk_… -Dket.host=https://ket.example.com -jar app.jar` |

For Node:

```ts
import { initTracing } from "@ket/otel";

const shutdown = await initTracing({ key: "ket_sk_…", host: "https://ket.example.com" });
```

The Node package needs the OpenTelemetry packages next to it (they are peer dependencies, so your app pins them);
its [README](../../../packages/otel/README.md) lists the install line.

## Mobile apps

With the environment's public key: app start, screen loads, slow frames, network calls with `traceparent` to Ket and
the origins you allow, and errors as span events. On Android tracing is part of the [Android SDK](android.md)
(`KetConfig(tracing = false)` turns it off); its Gradle plugin `dev.ket.tracing` adds OkHttp calls without a code
change. The others are standalone packages:

| Platform | Package | Setup |
|---|---|---|
| iOS | `KetTracing` (Swift package) | `KetTracing.start(.init(key: "ket_pk_…", host: "https://ket.example.com"))` |
| Flutter | `ket_tracing` | `await KetTracing.init(key: 'ket_pk_…', host: 'https://ket.example.com')` |
| React Native | `@ket/react-native-tracing` | `KetTracing.init({ key: "ket_pk_…", host: "https://ket.example.com", storage: AsyncStorage })` |

Spans that could not be sent wait on the device and go first on the next start. Each package takes a `consent`
callback that gates recording.
