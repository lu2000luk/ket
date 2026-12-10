"""One-call OpenTelemetry for Python services sending to Ket (plan 21 §6.4).

    import ket_otel
    shutdown = ket_otel.init(key="ket_sk_...", host="https://ket.example.com")

Points the OTLP/HTTP trace and log exporters at Ket's receiver with the secret key, sets the 21 §6.1 resource
attributes and a parent-based ratio sampler from the env's ``tracing.sample`` (read once from
``GET /f/v1/bootstrap``), bridges the ``logging`` module, and instruments every installed OpenTelemetry
instrumentation library. Standard ``OTEL_*`` variables still win. Returns a shutdown function (a no-op when off).
"""

from __future__ import annotations

import json
import logging
import os
import urllib.request
from typing import Any, Callable, Optional

__all__ = ["init", "env_settings", "settings"]
__version__ = "0.1.0"

_log = logging.getLogger("ket_otel")


def env_settings(host: str, key: str, timeout: float = 5.0) -> Optional[dict]:
    """The env's tracing settings from ``GET /f/v1/bootstrap`` (None when Ket cannot be reached)."""
    req = urllib.request.Request(host.rstrip("/") + "/f/v1/bootstrap", headers={"authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (the configured Ket host)
            t = json.loads(r.read()).get("tracing")
            return t if isinstance(t, dict) else None
    except Exception as e:  # noqa: BLE001
        _log.debug("ket_otel: tracing settings unavailable: %s", e)
        return None


def settings(
    key: Optional[str] = None,
    host: Optional[str] = None,
    service: Optional[str] = None,
    version: Optional[str] = None,
    environment: Optional[str] = None,
    sample: Optional[float] = None,
    tracing: bool = True,
    use_env_settings: bool = True,
) -> Optional[dict]:
    """What ``init`` configures (pure apart from the bootstrap read): None when tracing is off."""
    key = key or os.environ.get("KET_SECRET_KEY") or os.environ.get("KET_KEY")
    host = (host or os.environ.get("KET_HOST") or "").rstrip("/")
    if not tracing or os.environ.get("OTEL_SDK_DISABLED", "").lower() == "true" or not key or not host:
        return None
    env = env_settings(host, key) if use_env_settings else None
    if env is not None and env.get("enabled") is False:
        return None
    env = env or {}
    attrs = {
        "service.name": service or env.get("service") or os.environ.get("OTEL_SERVICE_NAME"),
        "service.version": version,
        "deployment.environment.name": environment,
        "telemetry.distro.name": "ket-otel",
        "telemetry.distro.version": __version__,
        "ket.source": "sdk:python",
    }
    return {
        "endpoint": host + "/otlp/v1",
        "headers": {"authorization": "Bearer " + key},
        "sample": float(sample if sample is not None else env.get("sample", 1.0)),
        "resource": {k: v for k, v in attrs.items() if v},
    }


def init(
    key: Optional[str] = None,
    host: Optional[str] = None,
    *,
    service: Optional[str] = None,
    version: Optional[str] = None,
    environment: Optional[str] = None,
    sample: Optional[float] = None,
    tracing: bool = True,
    use_env_settings: bool = True,
    logs: bool = True,
    instrument: bool = True,
) -> Callable[[], None]:
    """Configures the global tracer (and logger) provider for Ket. Returns a shutdown function."""
    s = settings(key, host, service, version, environment, sample, tracing, use_env_settings)
    if s is None:
        return lambda: None

    from opentelemetry import trace
    from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
    from opentelemetry.sdk.resources import OTELResourceDetector, Resource
    from opentelemetry.sdk.trace import TracerProvider
    from opentelemetry.sdk.trace.export import BatchSpanProcessor
    from opentelemetry.sdk.trace.sampling import ParentBased, TraceIdRatioBased

    # OTEL_RESOURCE_ATTRIBUTES wins over Ket's attributes
    resource = Resource.create(s["resource"]).merge(OTELResourceDetector().detect())
    sampler = None if os.environ.get("OTEL_TRACES_SAMPLER") else ParentBased(TraceIdRatioBased(s["sample"]))
    provider = TracerProvider(resource=resource, sampler=sampler)
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(**_exporter(s, "traces"))))
    trace.set_tracer_provider(provider)
    stops: list[Callable[[], Any]] = [provider.shutdown]

    if logs:
        stops.append(_logs(s, resource))
    if instrument:
        _instrument()

    def shutdown() -> None:
        for f in reversed(stops):
            f()

    return shutdown


def _exporter(s: dict, signal: str) -> dict:
    # an OTEL_EXPORTER_OTLP_* variable wins: the exporter reads it when the argument is not given
    up = signal.upper()
    kw: dict = {}
    if not (os.environ.get(f"OTEL_EXPORTER_OTLP_{up}_ENDPOINT") or os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT")):
        kw["endpoint"] = f"{s['endpoint']}/{signal}"
    if not (os.environ.get(f"OTEL_EXPORTER_OTLP_{up}_HEADERS") or os.environ.get("OTEL_EXPORTER_OTLP_HEADERS")):
        kw["headers"] = s["headers"]
    return kw


def _logs(s: dict, resource: Any) -> Callable[[], Any]:
    try:
        from opentelemetry.exporter.otlp.proto.http.log_exporter import OTLPLogExporter
        from opentelemetry.instrumentation.logging.handler import LoggingHandler
        from opentelemetry.logs import set_logger_provider
        from opentelemetry.sdk.logs import LoggerProvider
        from opentelemetry.sdk.logs.export import BatchLogRecordProcessor
    except ImportError as e:
        _log.warning("ket_otel: logs bridge unavailable: %s", e)
        return lambda: None
    lp = LoggerProvider(resource=resource)
    lp.add_log_record_processor(BatchLogRecordProcessor(OTLPLogExporter(**_exporter(s, "logs"))))
    set_logger_provider(lp)
    handler = LoggingHandler(level=logging.NOTSET, logger_provider=lp)
    logging.getLogger().addHandler(handler)

    def stop() -> None:
        logging.getLogger().removeHandler(handler)
        lp.shutdown()

    return stop


def _instrument() -> None:
    """Every installed instrumentation library (the ``opentelemetry_instrumentor`` entry points), as
    ``opentelemetry-instrument`` does; one that fails is skipped."""
    from importlib.metadata import entry_points

    off = {x.strip() for x in os.environ.get("OTEL_PYTHON_DISABLED_INSTRUMENTATIONS", "").split(",") if x.strip()}
    for ep in entry_points(group="opentelemetry_instrumentor"):
        if ep.name in off:
            continue
        try:
            ep.load()().instrument()
        except Exception as e:  # noqa: BLE001
            _log.debug("ket_otel: instrumentation %s skipped: %s", ep.name, e)
