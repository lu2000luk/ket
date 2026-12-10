"""``ket-otel-instrument python app.py``: ``opentelemetry-instrument`` with the Ket exporter settings as ``OTEL_*``
variables (variables already set win)."""

from __future__ import annotations

import os
import shutil
import sys
from typing import Optional

from . import settings


def env_for(s: dict) -> dict:
    """The ``OTEL_*`` variables for the settings of ``ket_otel.settings``."""
    res = ",".join(f"{k}={v}".replace(" ", "%20") for k, v in s["resource"].items() if k != "service.name")
    env = {
        "OTEL_TRACES_EXPORTER": "otlp",
        "OTEL_LOGS_EXPORTER": "otlp",
        "OTEL_METRICS_EXPORTER": "none",
        "OTEL_EXPORTER_OTLP_PROTOCOL": "http/protobuf",
        "OTEL_EXPORTER_OTLP_ENDPOINT": s["endpoint"],
        "OTEL_EXPORTER_OTLP_HEADERS": "authorization=Bearer%20" + s["headers"]["authorization"][7:],
        "OTEL_TRACES_SAMPLER": "parentbased_traceidratio",
        "OTEL_TRACES_SAMPLER_ARG": str(s["sample"]),
        "OTEL_RESOURCE_ATTRIBUTES": res,
        "OTEL_PYTHON_LOGGING_AUTO_INSTRUMENTATION_ENABLED": "true",
    }
    if "service.name" in s["resource"]:
        env["OTEL_SERVICE_NAME"] = s["resource"]["service.name"]
    return env


def main(argv: Optional[list] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        print("usage: ket-otel-instrument <command> [args...]  (KET_SECRET_KEY and KET_HOST set)", file=sys.stderr)
        return 2
    s = settings()
    if s is not None:
        for k, v in env_for(s).items():
            os.environ.setdefault(k, v)
    exe = shutil.which("opentelemetry-instrument")
    if s is None or exe is None:
        # off, or the distro's launcher is missing: run the command as is
        os.execvp(argv[0], argv)
    os.execv(exe, [exe, *argv])
    return 0  # unreachable


if __name__ == "__main__":
    sys.exit(main())
