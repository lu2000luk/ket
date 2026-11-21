Android (Kotlin) SDK: crash, events, flags; filled by roadmap #42.

## Modules

- `:wire`: KPK v1 encoder (`dev.ket.wire`), pure Kotlin/JVM, Java 11 bytecode, no runtime dependencies. Follows `packages/wire/SPEC.md` and `SDK_SPEC.md`.

## Build and test

Needs JDK 21 (`mise.toml`); the wrapper pins Gradle 9.6.0. From this directory (Git Bash):

```sh
JAVA_HOME="/c/Program Files/Java/jdk-21.0.11" ./gradlew :wire:test
```

`:wire:test` runs every golden vector in `packages/wire/vectors` in place: encode vectors must match byte for byte; decode and reject vectors are decoder-only and show as skipped.
