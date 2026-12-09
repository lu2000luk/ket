# @ket/otel

One-call OpenTelemetry for Node (plan 21 §6.4): the OpenTelemetry Node SDK with its auto-instrumentation,
exporting traces and logs to Ket's OTLP receiver with a `ket_sk_` key. AGPL-3.0.

```sh
npm i @ket/otel @opentelemetry/api@1.10.0 @opentelemetry/sdk-node@0.302.0 @opentelemetry/sdk-trace@3.1.2 \
  @opentelemetry/resources@3.1.2 @opentelemetry/exporter-trace-otlp-http@0.302.0 \
  @opentelemetry/sdk-logs@3.1.2 @opentelemetry/exporter-logs-otlp-http@0.302.0 \
  @opentelemetry/auto-instrumentations-node@0.84.1
```

The OpenTelemetry packages are optional peer dependencies, so the app pins them.

```sh
KET_SECRET_KEY=ket_sk_… KET_HOST=https://ket.example.com node --import @ket/otel/register app.js
```

or in code, before anything else is imported:

```ts
import { initTracing } from "@ket/otel";
const shutdown = await initTracing({ key: process.env.KET_SECRET_KEY, host: "https://ket.example.com" });
```

- **Resource**: `service.name` (`OTEL_SERVICE_NAME`, the `service` option, the key's client slug from the env
  settings, `npm_package_name`), `service.version`, `deployment.environment.name` (`NODE_ENV`), `ket.source =
  sdk:node`, plus the default host and process attributes.
- **Sampling**: a parent-based ratio sampler from `sample`, else the env's `tracing.sample` (read once from
  `GET /f/v1/bootstrap`), else 1.
- **Env switch**: the env's `tracing.enabled: false` (or `tracing: false`, `OTEL_SDK_DISABLED=true`) makes the call
  a no-op; `envSettings: false` skips the bootstrap read.
- **Overrides**: `OTEL_EXPORTER_OTLP_*ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_TRACES_SAMPLER` and the other
  `OTEL_*` variables win over Ket's defaults.
- **Logs**: the OTel logs bridge exports log records to `/otlp/v1/logs` (`logs: false` turns it off).
- **Ket's own calls** (21 §6.5): while a span is active, `@ket/js/node` flag calls and `@ket/api` requests carry its
  `traceparent` and `tracestate`, so Ket's request trace joins yours. Batched event flushes carry none.

`initTracing` returns the shutdown function (flush and stop); `register` calls it on `beforeExit` and SIGTERM.
