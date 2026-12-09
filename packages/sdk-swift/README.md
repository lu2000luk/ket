# KetTracing (iOS)

Zero-config tracing for iOS apps sending to Ket (plan 21 §6.3), standalone until the full Swift SDK (#43, Later,
OXU-176) absorbs it. Swift Package: `.package(path: "packages/sdk-swift")`, product `KetTracing`.

```swift
KetTracing.start(.init(key: "ket_pk_...", host: "https://ket.example.com"))
// SwiftUI screens
ContentView().ketTraced("Home")
// a custom URLSession
KetTracing.instrument(config)
```

It reads the env's tracing settings from `GET /f/v1/bootstrap` with the publishable key and records `app_start.cold`
(process start to the first active state), `screen_load` per view controller (`viewDidLoad` to `viewDidAppear`) and
`.ketTraced` SwiftUI screen, one `frames` span per screen visit with slow and frozen frames (`CADisplayLink`), and
URLSession client spans (`KetURLProtocol` on `URLSession.shared`; `urlSession = false` opts out) with `traceparent`
for Ket's host and the env's `propagate_origins` only. Spans go to `<host>/otlp/v1/traces` as OTLP/HTTP JSON
(`ket.source=sdk:ios`); a batch Ket could not take waits in Caches and goes first on the next start. `consent` gates
recording, `tracing = false` turns it off. It is its own small tracer, not opentelemetry-swift (budget: ≤ 400 KB arm64).

Tests: `swift test` (not run in the build that added it: no Swift toolchain on that machine).
