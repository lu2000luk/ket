# Java and Kotlin servers (`dev.ket:ket-server`)

The JVM server SDK: events, local flag evaluation, user tokens, crash reports and computed values. Java 11 or later,
from Java or Kotlin, with no dependency beyond the Kotlin standard library. It is not on Maven yet: add
`packages/sdk-kotlin` to your build as a Gradle included build and depend on `dev.ket:ket-server`.

```java
KetServerOptions o = new KetServerOptions("https://ket.example.com");
KetServer ket = new KetServer("ket_sk_…", o);

ket.capture("u_42", "order_paid", Map.of("total", 42.5));
ket.identify("u_42", Map.of("plan", "pro"), null, "anon_1");
ket.group("u_42", "company", "acme", Map.of("name", "Acme"));
```

## Flags

```java
Map<String, Object> ctx = Map.of("user", Map.of("appId", "u_42", "props", Map.of("plan", "pro")));
boolean on = ket.getFlags().getBool(ctx, "new-checkout", false);
FlagResult r = ket.getFlags().evaluate(ctx, "size", "small", FlagType.ENUM);
```

The rules are downloaded on first use and kept current over a stream; reads are evaluated in memory and log
exposures.

## Crashes, tokens, shutdown

Uncaught exceptions are reported by default; `ket.captureException(e, "u_42")` reports a handled one. With
`o.setIdentitySecret(new IdentitySecret("env_…", "…", "…"))`, `ket.mintUserToken("u_42")` mints the
[user token](README.md#user-tokens) for the browser. Call `ket.shutdown()` before the process exits: it sends what
is queued, waiting out retries for 30 s at most.

The OpenFeature provider is `dev.ket.openfeature.KetProvider`. More in the
[package README](../../../packages/sdk-kotlin/README.md#jvm-server-sdk-server-devketserver).
