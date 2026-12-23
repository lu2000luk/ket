# Tracing and OpenTelemetry

Ket takes OpenTelemetry traces and logs at `/otlp/v1/traces` and `/otlp/v1/logs`. Any OpenTelemetry SDK or
Collector can send there with a Ket key in the `Authorization` header; the packages on this page do the setup in
one call and read the environment's tracing settings (on or off, sample rate, what each platform records) from Ket:
the environment's settings → **Observability** → **SDK tracing**, or `tracing_settings.update`. The
[OpenTelemetry guide](../../guides/opentelemetry.md) covers the endpoints, limits and Collector setup.

## Servers

Each takes the environment's secret key and Ket's URL, as options or as `KET_SECRET_KEY` and `KET_HOST`. They
instrument the common libraries of their platform and send traces and logs; `OTEL_*` variables you set win.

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

Standalone tracing packages, with the environment's public key: app start, screen loads, navigation, network
calls with `traceparent` to Ket and the origins you allow, and errors as span events.

| Platform | Package | Setup |
|---|---|---|
| iOS | `KetTracing` (Swift package) | `KetTracing.start(.init(key: "ket_pk_…", host: "https://ket.example.com"))` |
| Flutter | `ket_tracing` | `await KetTracing.init(key: 'ket_pk_…', host: 'https://ket.example.com')` |
| React Native | `@ket/react-native-tracing` | `KetTracing.init({ key: "ket_pk_…", host: "https://ket.example.com", storage: AsyncStorage })` |

Spans that could not be sent wait on the device and go first on the next start. Each package takes a `consent`
callback that gates recording.
