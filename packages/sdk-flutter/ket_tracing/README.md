# ket_tracing (Flutter)

Zero-config tracing for Flutter apps sending to Ket (plan 21 §6.3), standalone until the full Flutter SDK (#137)
absorbs it.

```dart
await KetTracing.init(key: 'ket_pk_...', host: 'https://ket.example.com');
MaterialApp(navigatorObservers: [KetNavigatorObserver()], ...);
dio.interceptors.add(KetDioInterceptor()); // import 'package:ket_tracing/dio.dart'
```

It reads the env's tracing settings from `GET /f/v1/bootstrap` with the publishable key and records `app_start.cold`
(init to the first frame), `navigation` spans, and client spans for every `dart:io` `HttpClient` (through
`HttpOverrides.global`) and Dio, with `traceparent` for Ket's host and the env's `propagate_origins` only. Spans go
to `<host>/otlp/v1/traces` as OTLP/HTTP JSON (`ket.source=sdk:flutter`); a batch Ket could not take waits in a file
in the temp directory (`queueDir`) and goes first on the next start. `consent: () => bool` gates recording,
`tracing: false` turns it off.

Tests: `flutter test` (Flutter from `mise.toml`; not run in the build that added it: no Flutter toolchain on that
machine). Budget (21 §6.3): ≤ 50 KB of Dart (`node scripts/ci/mobile-tracing-size.mjs`).
