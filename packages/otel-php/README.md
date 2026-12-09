# ket/otel (PHP)

One-call OpenTelemetry for PHP services sending traces and logs to Ket (plan 21 §6.4).

`composer require ket/otel`, then set `KET_SECRET_KEY` and `KET_HOST`: Composer's autoload runs `KetOtel::init()`
(`KET_OTEL_AUTOLOAD=false` turns that off). Or call it yourself:

```php
\Ket\Otel\KetOtel::init(['key' => 'ket_sk_...', 'host' => 'https://ket.example.com']);
```

It reads the env's tracing settings from `GET /f/v1/bootstrap` once (`enabled`, `sample`, the key's client as
`service.name`), exports spans and logs over OTLP/HTTP protobuf to `<host>/otlp/v1/{traces,logs}` with the key, sets
the 21 §6.1 resource (`ket.source=sdk:php`) and a parent-based ratio sampler, and registers the SDK globally. With
`ext-opentelemetry`, the `open-telemetry/opentelemetry-auto-*` packages (Laravel, Symfony, PDO, Guzzle, ...) report
through it. `OTEL_*` variables win; `OTEL_SDK_DISABLED=true` or `'tracing' => false` turns it off.

Tests: `composer install && vendor/bin/phpunit` (PHP from `mise.toml`; not run in the build that added it: no PHP
toolchain on that machine).
