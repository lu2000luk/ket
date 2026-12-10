// @ket/otel (21 §6.4, §6.5): config resolution (OTEL_* overrides, env settings) and, when the OpenTelemetry
// packages are installed (optional peers), a smoke test: a span with the 21 §6.1 resource reaches a mock OTLP
// endpoint, and the Ket SDK trace headers name the active span.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { describe, test } from "node:test";
import { envSettings, initTracing, resolve } from "../src/index.ts";

describe("resolve", () => {
  test("key, host and the resource from the config, env settings for sample and service", () => {
    const r = resolve(
      { key: "ket_sk_x", host: "https://ket.test/" },
      { NODE_ENV: "production" },
      {
        enabled: true,
        sample: 0.1,
        service: "api",
      },
    );
    assert.equal(r.enabled, true);
    assert.equal(r.tracesUrl, "https://ket.test/otlp/v1/traces");
    assert.equal(r.logsUrl, "https://ket.test/otlp/v1/logs");
    assert.deepEqual(r.headers, { authorization: "Bearer ket_sk_x" });
    assert.equal(r.sample, 0.1);
    assert.equal(r.resource["service.name"], "api");
    assert.equal(r.resource["deployment.environment.name"], "production");
    assert.equal(r.resource["ket.source"], "sdk:node");
  });

  test("OTEL_* variables win", () => {
    const r = resolve(
      { key: "k", host: "https://ket.test", service: "mine", sample: 0.5 },
      {
        OTEL_SERVICE_NAME: "theirs",
        OTEL_EXPORTER_OTLP_ENDPOINT: "http://collector:4318",
        OTEL_EXPORTER_OTLP_HEADERS: "x=y",
        OTEL_TRACES_SAMPLER: "always_on",
      },
    );
    assert.equal(r.resource["service.name"], "theirs");
    assert.equal(r.tracesUrl, undefined);
    assert.equal(r.headers, undefined);
    assert.equal(r.sample, undefined);
  });

  test("off: tracing false, the env's enabled false, OTEL_SDK_DISABLED, or nothing to send to", () => {
    const c = { key: "k", host: "https://ket.test" };
    assert.equal(resolve({ ...c, tracing: false }, {}).enabled, false);
    assert.equal(resolve(c, {}, { enabled: false }).enabled, false);
    assert.equal(resolve(c, { OTEL_SDK_DISABLED: "true" }).enabled, false);
    assert.equal(resolve({}, {}).enabled, false);
    assert.equal(resolve({}, { KET_SECRET_KEY: "k", KET_HOST: "https://h" }).enabled, true);
  });
});

/** A mock Ket: the bootstrap with tracing on and an OTLP/HTTP JSON receiver. */
async function mockKet() {
  const got: { path: string; body: string; auth?: string }[] = [];
  const server = createServer((req, res) => {
    const parts: Buffer[] = [];
    req.on("data", (c) => parts.push(c));
    req.on("end", () => {
      got.push({
        path: req.url ?? "",
        body: Buffer.concat(parts).toString(),
        auth: req.headers.authorization,
      });
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        req.url === "/f/v1/bootstrap"
          ? JSON.stringify({ tracing: { enabled: true, sample: 1, service: "checkout" } })
          : "{}",
      );
    });
  });
  await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
  return {
    got,
    host: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    close: () => server.close(),
  };
}

test("envSettings reads the bootstrap with the key", async () => {
  const k = await mockKet();
  try {
    assert.deepEqual(await envSettings(k.host, "ket_sk_x"), {
      enabled: true,
      sample: 1,
      service: "checkout",
    });
    assert.equal(k.got[0]?.auth, "Bearer ket_sk_x");
  } finally {
    k.close();
  }
});

const installed = await import("@opentelemetry/sdk-node" as string).then(
  () => true,
  () => false,
);

test("smoke: a span with the resource attributes reaches the OTLP endpoint", {
  skip: !installed && "OpenTelemetry packages not installed",
}, async () => {
  const k = await mockKet();
  try {
    const shutdown = await initTracing({
      key: "ket_sk_x",
      host: k.host,
      instrumentations: [],
      logs: false,
      version: "1.2.3",
    });
    const api = (await import("@opentelemetry/api" as string)) as {
      trace: {
        getTracer(n: string): {
          startActiveSpan<T>(
            n: string,
            f: (s: { end(): void; spanContext(): { traceId: string } }) => T,
          ): T;
        };
      };
    };
    let traceId = "";
    let headers: Record<string, string> = {};
    api.trace.getTracer("t").startActiveSpan("work", (s) => {
      traceId = s.spanContext().traceId;
      headers = (
        (globalThis as Record<symbol, unknown>)[Symbol.for("ket.trace.headers")] as () => Record<
          string,
          string
        >
      )();
      s.end();
    });
    await shutdown();
    assert.match(headers.traceparent ?? "", new RegExp(`^00-${traceId}-[0-9a-f]{16}-01$`));
    const sent = k.got.find((g) => g.path === "/otlp/v1/traces");
    assert.ok(sent, "spans exported");
    assert.equal(sent.auth, "Bearer ket_sk_x");
    const body = JSON.parse(sent.body);
    const attrs = Object.fromEntries(
      body.resourceSpans[0].resource.attributes.map(
        (a: { key: string; value: { stringValue?: string } }) => [a.key, a.value.stringValue],
      ),
    );
    assert.equal(attrs["service.name"], "checkout");
    assert.equal(attrs["service.version"], "1.2.3");
    assert.equal(attrs["ket.source"], "sdk:node");
    assert.equal(body.resourceSpans[0].scopeSpans[0].spans[0].name, "work");
  } finally {
    k.close();
  }
});
