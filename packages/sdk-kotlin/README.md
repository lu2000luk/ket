Kotlin/JVM SDKs: the Android SDK `dev.ket:ket-android` (roadmap #42: events, identity, consent, offline queue with KPK transport, remote-evaluated flags, crashes, computed values) and the JVM server SDK `dev.ket:ket-server` for Java and Kotlin (roadmap #44: events, local flag evaluation, crashes, user tokens, computed values), plus an OpenFeature provider.

## Modules

- `:wire`: KPK v1 encoder (`dev.ket.wire`), pure Kotlin/JVM, Java 11 bytecode, no runtime dependencies. Follows `packages/wire/SPEC.md` and `SDK_SPEC.md`.
- `:wire`: also the crash envelope framing and `Throwable` → `ket.crash` `exception` list (06 §2.2).
- `:flags`: Kotlin/JVM port of flags-core (`dev.ket.flags`: murmur3 bucketing, KIR load/validate/eval, semver, and flag payload evaluation `loadFlags` / `evaluateFlag` / `evaluateAllFlags` / `checkType` with typed results, 05 §4.3–§4.4, R-14). `:server` evaluates with it; `:core` uses its JSON reader and typed check.
- `:core`: the whole SDK in plain Kotlin (`dev.ket`), behind small interfaces (`QueueStore`, `KeyValueStore`, `HttpTransport`, `Clock`, `Scheduler`), so it is tested on the JVM. Mirrors `@ket/js` (`packages/sdk-js`).
- `:server`: the JVM server SDK (`dev.ket.server`), plain JVM, Java 11 bytecode, no dependency beyond the Kotlin stdlib (`java.net.http` transport).
- `:openfeature`: `dev.ket.openfeature.KetProvider`, an OpenFeature provider over `:server`'s local evaluation; the only module that depends on the OpenFeature Java SDK (`dev.openfeature:sdk:1.23.0`, Apache-2.0).
- `:sdk`: the Android library (`dev.ket.android`, minSdk 21): a raw `SQLiteOpenHelper` queue, SharedPreferences, `ActivityLifecycleCallbacks`, and `Ket.init(context, …)`. No dependencies beyond the Kotlin stdlib.

## Usage

```kotlin
class App : Application() {
    override fun onCreate() {
        super.onCreate()
        // Call it here, so the lifecycle callbacks see the first activity.
        ket = Ket.init(this, "ket_pk_…", KetConfig(host = "https://ket.example.internal"))
    }
}

ket.track("checkout_started", mapOf("cart_value" to 42))
ket.identify("u_42", set = mapOf("plan" to "pro"), userToken = tokenFromYourBackend)
ket.group("company", "acme")
ket.screen("Cart")
ket.register(mapOf("tier" to "gold"))   // super properties
ket.reset()                              // on logout: new anonymous id and session
ket.optOut() / ket.optIn()             // every purpose; both record a $consent proof
ket.setConsent(mapOf(Purpose.ANALYTICS to true, Purpose.MARKETING to false), source = "banner", policyVersion = "3")
ket.consent()                            // Purpose -> GRANTED / DENIED / PENDING; ket.onConsentChange { … }
ket.flush()

if (ket.flags.getBool("new-checkout", false)) { … }   // logs $flag_exposure
ket.flags.getString / getNumber / getInt / getEnum / getJson(key, default)
val off = ket.flags.onChange("*") { d -> … }           // called on an SDK thread
ket.flags.getDetails("size", "small", FlagType.ENUM)  // FlagResult with errorCode, no exposure
ket.captureException(e, mapOf("screen" to "cart"))  // handled crash, with $active_flags
ket.computed.getValue("price") { v, err -> … }       // /c/v1 values (ETag revalidated); getUserValues(keys) for the current user
ket.shutdown()                                       // flush, stop threads, remove the crash handler
```

Crashes (06 §2.1): uncaught exceptions are written to `filesDir/<name>-crashes` on the crashing thread and sent to `POST /i/v1/envelope` on the next start (at most 30 envelopes / 5 MB, oldest dropped); an ANR watchdog reports a main looper blocked for more than 5 s (not while a debugger is attached); on API 30+ `ApplicationExitInfo` reports ANRs and native crashes of earlier runs (the first run only marks the history). Without a crash directory (no persistence, cookieless) an uncaught crash is sent from a separate thread, waiting at most 2 s. `captureException` stores in the background and sends the same exception at most once per 5 s, 30 per minute. Crashes carry `extra.$active_flags` (the flags read, ≤ 50, 05 §7.1) and identify the user only with consent granted. `cookieless = true` stores nothing (memory queue, no crash files), sets consent bit 15 and disables identify/alias.

Consent (06 §5.3.2): `setConsent` / `grantAll` / `denyAll` record a per-purpose decision (stored with the identity, a `$consent` proof record sent even when analytics is denied); events carry PRESENT plus the granted purposes; revoking analytics clears held and queued events, stored crashes, the session, the flag cache and the identity. Under `AUTO` the edge decides by region (no bootstrap call on Android yet).

The server SDK takes `Capture.consent = mapOf("analytics" to true, …)` per event (else the edge keeps analytics only) and `setConsent(userId, purposes, source, policyVersion)` for a decision made in your backend.

`KetConfig` options: `consent` (`AUTO` = granted with no recorded decision, `GRANTED`, `PENDING`, `DENIED`), `persistence`, `flushAt` (50), `flushIntervalMs` (30 s), `sessionIdleMinutes` (30), `appVersion`, `client`, `wire` (`KPK` / `JSON`), `debug`, `userToken`, `userTokenProvider` (called with the app user id when no token is set or it expires within a minute, 10 s timeout), `beforeSend`, `captureLifecycle` (on: `$app_installed`, `$app_updated`, `$app_opened`, `$app_backgrounded`, `$deep_link_opened`), `captureScreens` (off: `$screen` per resumed Activity, named after its class), `cookieless` (off), `captureCrashes` (on), `crashSampleRate` (1.0), `ignoreErrors` (regexes on `Type: message`), `beforeSendCrash` (redact or drop a crash item before it is stored). Install and update detection needs storage: with `persistence = false` or `cookieless` no `$app_installed` / `$app_updated` is sent; under `PENDING` the version is recorded once consent is granted.

Behaviour follows `packages/wire/SDK_SPEC.md`: every event is persisted on capture with an explicit uuid; batches of up to 1000 events are frozen into KPK frames (deflate-raw at 4 KiB and up) and resent byte-identically with full-jitter backoff (1 s to 5 min, `Retry-After`, 7-day cap); 413 splits, 415 re-encodes uncompressed, `unsupported_wire_version` falls back to JSON, 401/403 pause for an hour; queue caps 50k events / 20 MB; drops and retries are reported in `SDK_STATS`. Flags come from `POST /f/v1/evaluate` and are cached per identity in SharedPreferences, so an offline start serves the last values; with nothing cached every getter returns its default. A changed `cfg_version`, identify/reset and returning to the foreground (after 60 s) refetch.

### Custom UIs (`KetUiHost`, 19 §7.7)

UI Kit items whose `ui.json` `platforms` include `android` render in a `KetUiHost` view: a WebView with Ket's local shell page (`sdk/src/main/assets/ket-ui/shell.html`) under `<host>/u/v1/<pk>/`, the same chunks as the web, each checked against its content hash and SRI and cached on disk by hash (`cacheDir/ket-ui`), so a UI shown once shows offline. Props and actions go over a `@JavascriptInterface` bridge; the UI gets the env's look tokens (the web `derive`, ported), its strings, and `env.platform = "android"`, dark mode, font scale (also the WebView text zoom), reduced motion and `mobile`/`tablet` from the system. Every other request is refused; links open in the browser. A UI that is not bound for Android, fails to load, fails a check or does not mount in 3 s runs your `fallback`.

```kotlin
val host = KetUiHost(activity, ket)          // transparent, fills its parent: add it over your content
root.addView(host)
host.showConsentBanner(fallback = { showOwnBanner() })    // grantAll / denyAll / save record the decision
thread { ket.ui.checkSurvey()?.let { s -> host.post { host.showSurvey(s) } } }  // answers go out as ket.feedback
host.show("in_app:welcome", UiShowOptions(props = mapOf("message" to msg), actions = mapOf("click" to UiAction { args -> open(args[0]); null })))
ket.ui.prefetch("survey")                     // download a UI's files ahead of its show
ket.postFeedback("Love it", source = "widget") // blocking; ket.sendFeedback(…) { id, err -> } is the async form
```

Default actions per kind: the consent banner's `grantAll`, `denyAll`, `save(granted)`, `dismiss`; the survey's `answer(id, value)`, `next`, `back`, `submit(answers?)`, `dismiss`; the feedback widget's and crash dialog's `submit(item)`, `close`. Your `actions` add to or replace them. Events: `$ui_shown` (`$ui_load_ms`), `$ui_action`, `$ui_dismissed`, `$ui_failed` (`$ui_reason`), with `$ui_id`, `$ui_version`, `$ui_variant`, `$ui_slot`, `$ui_kind`. Survey kits (`survey_kit`) are not loaded by the host yet: a survey template mounts with its own inputs.

Not in the Android SDK yet: NDK minidumps, local flag evaluation, in-app messages, computed streams (`/c/v1/stream`; values are read on demand), `ai.trackInteraction`, and publishing to Maven.

## JVM server SDK (`:server`, `dev.ket.server`)

A stateless client for app servers, authenticated with an env `ket_sk_` key; usable from Java and Kotlin (Java 11+). It mirrors `@ket/js/node` (`packages/sdk-js/src/server.ts`).

```java
KetServerOptions o = new KetServerOptions("https://ket.example.internal");   // host is required (OD-75)
o.setIdentitySecret(new IdentitySecret("env_…", "kid_…", "ket_idsec_…"));
KetServer ket = new KetServer("ket_sk_…", o);

ket.capture("u_42", "order_paid", Map.of("total", 42.5));
Capture c = new Capture("signup"); c.setAnonymousId("anon_1"); ket.capture(c);   // timestamp, uuid, groups, set, setOnce, unset, sessionId
ket.identify("u_42", Map.of("plan", "pro"), null, "anon_1");                     // links the anonymous id
ket.alias("u_43", "u_42");
ket.group("u_42", "company", "acme", Map.of("name", "Acme"));
String token = ket.mintUserToken("u_42");            // also UserTokens.mint(secret, appUserId, ttlS, nowS)

Map<String, Object> ctx = Map.of("user", Map.of("appId", "u_42", "props", Map.of("plan", "pro")));
boolean on = ket.getFlags().getBool(ctx, "new-checkout", false);                 // getString/getNumber/getInt/getEnum/getJson
FlagResult r = ket.getFlags().evaluate(ctx, "size", "small", FlagType.ENUM);     // value, variant, reason, errorCode, …

ket.captureException(e, "u_42");                     // uncaught exceptions are reported by default
ComputedValue v = ket.getComputed().getValue("price");                           // /c/v1, blocking; getUserValues, getUserKv, setUserKv
ket.flush();
ket.shutdown();                                       // drains, waiting out backoffs for up to 30 s
```

Events: a memory queue of 10,000 events (oldest dropped and counted), batches at 500 events or 1 s, at most 1000 events per KPK frame, one request in flight on a daemon thread (`flush()` runs on the caller), 10 s request timeout, and the SDK_SPEC §4 response table (full-jitter backoff 1 s to 5 min with `Retry-After`, 7-day cap, 413 split, 415 re-encode, JSON fallback on `unsupported_wire_version`, 1 h pause on 401/403, SDK_STATS). Frames over 4 KiB are compressed with deflate-raw (codec 1): the JDK has no zstd and the SDK takes no dependency for it.

Flags are evaluated locally (05 §6.3): the first access of `flags` starts `GET /f/v1/rules` (gzip, ETag) and `GET /f/v1/stream` on a daemon thread (`put`, `patch`, a `put` mid-stream replaces everything, a patch on another base refetches the rules; reconnect with jittered backoff 0.5 s → 30 s, also after 60 s without data; after 3 failed connects the rules are polled with `If-None-Match` every 30 s). Until the first payload, evaluations wait up to `initTimeoutMs` (2 s) from start, then return the default with `ERROR` / `NOT_READY`; `awaitReady()` waits explicitly. `server`-locality flags go to `POST /f/v1/evaluate` (all of them, once per context), cached for `serverFlagTtlMs` (30 s) and invalidated by stream changes that touch them, with a `remoteTimeoutMs` of 50 ms (`ERROR` / `REMOTE_TIMEOUT`). Reads log `$flag_exposure` on the event queue, deduplicated per (unit, flag, variant) for 1 h in a 50k LRU. `rulesPath` evaluates from a payload file with no network. `evaluateAll(ctx)` gives every local result without exposures.

Crashes: `captureException` and (with `captureUncaught`, default on) a chained default uncaught-exception handler send `ket.crash` envelopes to `POST /i/v1/envelope` before queued events, with the same retry rules; `release`, `crashSampleRate`, `ignoreErrors` (regexes on `Type: message`) and `beforeSendCrash` shape them. A server handles many users, so crashes carry no `$active_flags`.

Options (`KetServerOptions` setters): `flushAt`, `flushIntervalMs`, `maxQueue`, `timeoutMs`, `identitySecret`, `beforeSend`, `debug`, `logger`, `transport` (default `JdkHttpTransport`), `clock`, `scheduler`, `random`, `initTimeoutMs`, `serverFlagTtlMs`, `remoteTimeoutMs`, `rulesPath`, `captureUncaught`, `release`, `crashSampleRate`, `ignoreErrors`, `beforeSendCrash`.

### OpenFeature (`:openfeature`)

```java
OpenFeatureAPI.getInstance().setProviderAndWait(new KetProvider(ket));
Client client = OpenFeatureAPI.getInstance().getClient();
client.getBooleanValue("new-checkout", false, new MutableContext("u_42").add("plan", "pro"));
```

The targeting key is `user.appId`, `anonymousId` is `user.anonymousId`, the attributes `user`, `group`, `device`, `app`, `ctx`, `env` and `client` are Ket context roots, and any other attribute is `user.props.<name>`. Ket's reasons are OpenFeature's; flag metadata carries `ruleId`, `reasonDetail`, `flagId`, `flagVersion` and `experimentId`.

## Build and test

Needs JDK 21 (`mise.toml`; the wrapper pins Gradle 9.6.0) and an Android SDK with platform 36 (AGP 9.4.1). From this directory (Git Bash):

```sh
export JAVA_HOME="/c/Program Files/Java/jdk-21.0.11" ANDROID_HOME="$LOCALAPPDATA/Android/Sdk"
./gradlew build          # every module: tests, Android lint, AAR
./gradlew :core:test     # the SDK logic on the JVM
./gradlew --stop
```

`:wire:test` runs every golden vector in `packages/wire/vectors` in place: encode vectors must match byte for byte; decode and reject vectors are decoder-only and show as skipped. `:flags:test` runs `packages/flag-vectors`. `:flags:test` also runs every SDK case of `flags.json`. `:server:test` covers the queue and retry table, the golden user token, rules/stream/polling, server-locality flags, exposures, crashes and computed reads with a fake transport and clock, plus a Java source test of the public API. `:openfeature:test` runs the provider through the OpenFeature client. `:core:test` covers the queue (batching, restart persistence, retry/backoff, 413/415/400/401, caps, drop accounting), identity and reset, consent, cookieless mode, shutdown, crashes (disk store, next-start send, consent), computed reads, and flags (typed getters, cache, exposures, listeners) with fake storage, transport and a manual clock. `:core:test` also covers the custom UI protocol (`UiTest`: descriptors for `ui_platform: android`, hash and SRI checks, the disk cache and offline shows, the init message and look tokens, the banner and survey actions over the bridge, `$ui_*` events). `./gradlew :sdk:connectedAndroidTest` (a device or an emulator) runs `KetUiHostTest`: the fixture banner and survey rendered from the same chunks in the WebView, submitted through the bridge against a fake transport, and shown again offline. The shell page itself also runs in Chromium in `apps/web/e2e/sdk-ui/android-shell.sdk.ts` (`pnpm --filter web e2e:sdk-ui`). The SQLite store has no test of its own (no Robolectric); it implements the same `QueueStore` contract as `MemoryQueueStore`, which the core tests run against.

## OpenTelemetry Java agent extension (`dev.ket:ket-otel-extension`, 21 §6.4)

`otel-extension/` points the upstream agent at Ket:
`java -javaagent:opentelemetry-javaagent.jar -Dotel.javaagent.extensions=ket-otel-extension.jar -Dket.key=ket_sk_... -Dket.host=https://ket.example.com -jar app.jar`
(or `KET_SECRET_KEY` / `KET_HOST`). It reads the env's tracing settings from `GET /f/v1/bootstrap` once and sets the
OTLP/HTTP endpoint and key, the resource (`ket.source=sdk:java`, `-Dket.version`, `-Dket.environment`) and a
parent-based ratio sampler as defaults; every `otel.*` property or `OTEL_*` variable wins. `./gradlew :otel-extension:test`.
