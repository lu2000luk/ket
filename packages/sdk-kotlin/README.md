Android (Kotlin) SDK `dev.ket:ket-android` (roadmap #42): events, identity, consent, offline queue with KPK transport, and remote-evaluated flags.

## Modules

- `:wire`: KPK v1 encoder (`dev.ket.wire`), pure Kotlin/JVM, Java 11 bytecode, no runtime dependencies. Follows `packages/wire/SPEC.md` and `SDK_SPEC.md`.
- `:flags`: Kotlin/JVM port of flags-core (`dev.ket.flags`: murmur3 bucketing, KIR load/validate/eval, semver); `:core` uses only its JSON reader.
- `:core`: the whole SDK in plain Kotlin (`dev.ket`), behind small interfaces (`QueueStore`, `KeyValueStore`, `HttpTransport`, `Clock`, `Scheduler`), so it is tested on the JVM. Mirrors `@ket/js` (`packages/sdk-js`).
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
ket.optOut() / ket.optIn()
ket.flush()

if (ket.flags.getBool("new-checkout", false)) { … }   // logs $flag_exposure
ket.flags.getString / getNumber / getInt / getEnum / getJson(key, default)
val off = ket.flags.onChange("*") { d -> … }           // called on an SDK thread
```

`KetConfig` options: `consent` (`AUTO` = granted with no recorded decision, `GRANTED`, `PENDING`, `DENIED`), `persistence`, `flushAt` (50), `flushIntervalMs` (30 s), `sessionIdleMinutes` (30), `appVersion`, `client`, `wire` (`KPK` / `JSON`), `debug`, `userToken`, `userTokenProvider` (called with the app user id when no token is set or it expires within a minute, 10 s timeout), `beforeSend`, `captureLifecycle` (on: `$app_installed`, `$app_updated`, `$app_opened`, `$app_backgrounded`, `$deep_link_opened`), `captureScreens` (off: `$screen` per resumed Activity, named after its class).

Behaviour follows `packages/wire/SDK_SPEC.md`: every event is persisted on capture with an explicit uuid; batches of up to 1000 events are frozen into KPK frames (deflate-raw at 4 KiB and up) and resent byte-identically with full-jitter backoff (1 s to 5 min, `Retry-After`, 7-day cap); 413 splits, 415 re-encodes uncompressed, `unsupported_wire_version` falls back to JSON, 401/403 pause for an hour; queue caps 50k events / 20 MB; drops and retries are reported in `SDK_STATS`. Flags come from `POST /f/v1/evaluate` and are cached per identity in SharedPreferences, so an offline start serves the last values; with nothing cached every getter returns its default. A changed `cfg_version`, identify/reset and returning to the foreground (after 60 s) refetch.

Not in this SDK yet: crash and ANR capture (crash track), local flag evaluation, in-app messages, `computed`, `ai.trackInteraction`, cookieless mode, and publishing to Maven.

## Build and test

Needs JDK 21 (`mise.toml`; the wrapper pins Gradle 9.6.0) and an Android SDK with platform 36 (AGP 9.4.1). From this directory (Git Bash):

```sh
export JAVA_HOME="/c/Program Files/Java/jdk-21.0.11" ANDROID_HOME="$LOCALAPPDATA/Android/Sdk"
./gradlew build          # every module: tests, Android lint, AAR
./gradlew :core:test     # the SDK logic on the JVM
./gradlew --stop
```

`:wire:test` runs every golden vector in `packages/wire/vectors` in place: encode vectors must match byte for byte; decode and reject vectors are decoder-only and show as skipped. `:flags:test` runs `packages/flag-vectors`. `:core:test` covers the queue (batching, restart persistence, retry/backoff, 413/415/400/401, caps, drop accounting), identity and reset, consent, and flags (typed getters, cache, exposures, listeners) with fake storage, transport and a manual clock. The SQLite store has no test of its own (no Robolectric or instrumented tests); it implements the same `QueueStore` contract as `MemoryQueueStore`, which the core tests run against.
