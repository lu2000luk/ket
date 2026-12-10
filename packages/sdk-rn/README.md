# @ket/react-native-tracing

Zero-config tracing for React Native apps sending to Ket (plan 21 §6.3), standalone until the full React Native SDK
(#45) absorbs it.

```ts
import { KetTracing } from "@ket/react-native-tracing";
import AsyncStorage from "@react-native-async-storage/async-storage";

KetTracing.init({ key: "ket_pk_...", host: "https://ket.example.com", storage: AsyncStorage });
// React Navigation
<NavigationContainer ref={navigationRef} onReady={() => KetTracing.navigationIntegration(navigationRef)}>
```

It reads the env's tracing settings from `GET /f/v1/bootstrap` with the publishable key (`enabled`, `sample` per
session, `propagate_origins`, the `mobile` switches) and records `app_start.cold` (from the native module's process
start time when linked, else from when the bundle loaded), `fetch` and `XMLHttpRequest` client spans with
`traceparent` for Ket's host and the allowed origins only, `navigation` spans, and JS errors as `exception` span
events. Spans go to `<host>/otlp/v1/traces` as OTLP/HTTP JSON (`ket.source=sdk:react-native`); a batch Ket could not
take waits in `storage` and goes first on the next start. `consent: () => boolean` gates recording;
`tracing: false` turns it off.

Tests: `node --test test/*.test.ts`. Budget (21 §6.3): ≤ 50 KB of JS (`node scripts/ci/mobile-tracing-size.mjs`).
