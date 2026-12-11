# Android (`dev.ket:ket-android`)

The Android SDK in Kotlin: events and screens, identity, per-purpose consent, an offline queue, flags evaluated by
Ket, crashes and ANRs, computed values and the UI Kit host. It needs minSdk 21 and has no dependency beyond the
Kotlin standard library. It is not on Maven yet: add `packages/sdk-kotlin` to your build as a Gradle included
build and depend on `dev.ket:ket-android`.

Initialise it in your `Application`, so it sees the first activity:

```kotlin
class App : Application() {
    override fun onCreate() {
        super.onCreate()
        ket = Ket.init(this, "ket_pk_…", KetConfig(host = "https://ket.example.com"))
    }
}
```

## Events and users

```kotlin
ket.track("checkout_started", mapOf("cart_value" to 42))
ket.screen("Cart")
ket.identify("u_42", set = mapOf("plan" to "pro"), userToken = tokenFromYourBackend)
ket.group("company", "acme")
ket.reset() // on sign-out
```

Every event is stored in SQLite as it is captured and sent in batches, so nothing is lost offline or when the app
is killed.

## Consent

```kotlin
ket.setConsent(mapOf(Purpose.ANALYTICS to true, Purpose.MARKETING to false), source = "banner")
ket.optOut()
```

## Flags

```kotlin
if (ket.flags.getBool("new-checkout", false)) { /* the new checkout */ }
val size = ket.flags.getEnum("size", "small")
ket.flags.onChange("*") { details -> /* called on an SDK thread */ }
```

Ket evaluates the flags marked visible to client SDKs for the current user; reads log exposures.

## Crashes

Uncaught exceptions are saved on the crashing thread and sent on the next start; a main thread blocked for more
than 5 s is reported as an ANR. `ket.captureException(e)` reports a handled one. Upload ProGuard or R8 mappings with
`ket debug-files upload mapping.txt --type proguard --release <version>`.

More in the [package README](../../../packages/sdk-kotlin/README.md).
