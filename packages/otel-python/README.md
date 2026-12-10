# ket-otel

One-call OpenTelemetry for Python services sending traces and logs to Ket (plan 21 §6.4).

```python
import ket_otel
shutdown = ket_otel.init(key="ket_sk_...", host="https://ket.example.com")
```

or, with no code change: `KET_SECRET_KEY=... KET_HOST=... ket-otel-instrument python app.py`.

It reads the env's tracing settings from `GET /f/v1/bootstrap` (`enabled`, `sample`, the key's client as
`service.name`), exports spans and `logging` records over OTLP/HTTP to `<host>/otlp/v1/{traces,logs}` with the key,
sets the 21 §6.1 resource attributes (`ket.source=sdk:python`) and a parent-based ratio sampler, and instruments every
installed `opentelemetry-instrumentation-*` package (`opentelemetry-bootstrap -a install` adds them). `OTEL_*`
variables win over all of it; `OTEL_SDK_DISABLED=true` or `tracing=False` turns it off.

Tests: `python -m unittest discover -s tests` (the smoke test needs the package installed: `pip install -e .`).
