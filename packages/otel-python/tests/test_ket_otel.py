"""ket_otel against a mock Ket (bootstrap + OTLP receiver): settings, the CLI's variables, and a smoke span with the
21 §6.1 resource. The smoke test is skipped when the OpenTelemetry packages are not installed."""

import json
import logging
import os
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from unittest import mock

import ket_otel
from ket_otel.cli import env_for

try:
    from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import ExportTraceServiceRequest

    HAVE_OTEL = True
except ImportError:
    HAVE_OTEL = False


class Ket(BaseHTTPRequestHandler):
    tracing: dict = {"enabled": True, "sample": 0.5, "service": "billing"}
    got: list = []

    def do_GET(self):
        body = json.dumps({"tracing": self.tracing}).encode()
        self.got.append(("GET", self.path, dict(self.headers), b""))
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        self.got.append(("POST", self.path, dict(self.headers), body))
        self.send_response(200)
        self.send_header("content-length", "0")
        self.end_headers()

    def log_message(self, *a):
        pass


class KetOtelTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = HTTPServer(("127.0.0.1", 0), Ket)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.host = f"http://127.0.0.1:{cls.srv.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        Ket.got.clear()
        Ket.tracing = {"enabled": True, "sample": 0.5, "service": "billing"}
        self.env = mock.patch.dict(os.environ, {}, clear=False)
        self.env.start()
        for k in [k for k in os.environ if k.startswith(("OTEL_", "KET_"))]:
            del os.environ[k]

    def tearDown(self):
        self.env.stop()

    def test_settings_from_the_bootstrap(self):
        s = ket_otel.settings("ket_sk_1", self.host + "/", version="1.2.3")
        self.assertEqual(s["endpoint"], self.host + "/otlp/v1")
        self.assertEqual(s["headers"], {"authorization": "Bearer ket_sk_1"})
        self.assertEqual(s["sample"], 0.5)
        self.assertEqual(s["resource"]["service.name"], "billing")
        self.assertEqual(s["resource"]["service.version"], "1.2.3")
        self.assertEqual(s["resource"]["ket.source"], "sdk:python")
        _, path, headers, _ = Ket.got[0]
        self.assertEqual(path, "/f/v1/bootstrap")
        self.assertEqual(headers.get("Authorization") or headers.get("authorization"), "Bearer ket_sk_1")

    def test_off(self):
        self.assertIsNone(ket_otel.settings(None, self.host))
        self.assertIsNone(ket_otel.settings("k", self.host, tracing=False))
        os.environ["OTEL_SDK_DISABLED"] = "true"
        self.assertIsNone(ket_otel.settings("k", self.host))
        del os.environ["OTEL_SDK_DISABLED"]
        Ket.tracing = {"enabled": False}
        self.assertIsNone(ket_otel.settings("k", self.host))
        self.assertEqual(ket_otel.init("k", self.host)(), None)
        # Ket unreachable: the defaults
        s = ket_otel.settings("k", "http://127.0.0.1:9")
        self.assertEqual(s["sample"], 1.0)

    def test_cli_variables(self):
        env = env_for(ket_otel.settings("ket_sk_1", self.host, environment="prod"))
        self.assertEqual(env["OTEL_EXPORTER_OTLP_ENDPOINT"], self.host + "/otlp/v1")
        self.assertEqual(env["OTEL_EXPORTER_OTLP_HEADERS"], "authorization=Bearer%20ket_sk_1")
        self.assertEqual(env["OTEL_TRACES_SAMPLER"], "parentbased_traceidratio")
        self.assertEqual(env["OTEL_TRACES_SAMPLER_ARG"], "0.5")
        self.assertEqual(env["OTEL_SERVICE_NAME"], "billing")
        self.assertIn("deployment.environment.name=prod", env["OTEL_RESOURCE_ATTRIBUTES"])
        self.assertIn("ket.source=sdk:python", env["OTEL_RESOURCE_ATTRIBUTES"])

    @unittest.skipUnless(HAVE_OTEL, "OpenTelemetry packages not installed")
    def test_smoke_span_reaches_the_otlp_endpoint(self):
        from opentelemetry import trace

        shutdown = ket_otel.init(
            "ket_sk_smoke", self.host, version="2.0.0", environment="test", sample=1.0, instrument=False
        )
        with trace.get_tracer("smoke").start_as_current_span("checkout.pay"):
            logging.getLogger("smoke").warning("paid")
        shutdown()
        logs = [g for g in Ket.got if g[0] == "POST" and g[1] == "/otlp/v1/logs"]
        self.assertEqual(len(logs), 1)
        posts = [g for g in Ket.got if g[0] == "POST" and g[1] == "/otlp/v1/traces"]
        self.assertEqual(len(posts), 1)
        _, _, headers, body = posts[0]
        self.assertEqual(headers.get("authorization") or headers.get("Authorization"), "Bearer ket_sk_smoke")
        req = ExportTraceServiceRequest.FromString(body)
        rs = req.resource_spans[0]
        attrs = {a.key: a.value.string_value for a in rs.resource.attributes}
        self.assertEqual(attrs["service.name"], "billing")
        self.assertEqual(attrs["service.version"], "2.0.0")
        self.assertEqual(attrs["deployment.environment.name"], "test")
        self.assertEqual(attrs["ket.source"], "sdk:python")
        self.assertEqual(rs.scope_spans[0].spans[0].name, "checkout.pay")


if __name__ == "__main__":
    unittest.main()
