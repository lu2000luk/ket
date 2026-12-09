# ket-otel (Ruby)

One-call OpenTelemetry for Ruby services sending traces and logs to Ket (plan 21 §6.4).

```ruby
require "ket_otel"
KetOtel.configure(key: ENV["KET_SECRET_KEY"], host: "https://ket.example.com")
```

It reads the env's tracing settings from `GET /f/v1/bootstrap` once (`enabled`, `sample`, the key's client as
`service.name`) and configures the upstream SDK through its `OTEL_*` variables, so a variable you set wins: OTLP/HTTP
to `<host>/otlp/v1/{traces,logs}` with the key, the 21 §6.1 resource (`ket.source=sdk:ruby`), a parent-based ratio
sampler, `use_all` instrumentation (`opentelemetry-instrumentation-all`) and the logs SDK. A block gets the SDK's
configurator. `OTEL_SDK_DISABLED=true` or `tracing: false` turns it off.

Tests: `bundle exec ruby -Itest test/ket_otel_test.rb` (Ruby from `mise.toml`; not run in the build that added it:
no Ruby toolchain on that machine).
