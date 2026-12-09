// #407 (21 §6.2, §6.5): zero-config browser tracing through the real core: the bootstrap switch, consent, fetch and
// XHR client spans with traceparent only on allowed origins (Ket's own calls included, its ingest excluded), SPA
// routes, $trace_id on events, the OTLP/HTTP JSON export with the 21 §6.1 resource, and the @ket/js/otel bridge.
import { afterEach, describe, expect, test, vi } from "vitest";
import { ketOtlpExporter, otlpJson, useOtelContext } from "../src/otel.ts";
import * as tracing from "../src/tracing.ts";
import { mk, mockEdge, type Req, settle } from "./helpers.ts";

const ON = {
  enabled: true,
  sample: 1,
  propagate_origins: ["self", "https://*.example.com"],
  browser: { page_load: true, fetch: true, xhr: true, routes: true, vitals: true },
  event_trace_ids: true,
  service: "web",
  otlp: "/otlp/v1/traces",
};

const edge = (t: object = ON, mode = "opt_out") =>
  mockEdge((r) => {
    if (r.path === "/f/v1/bootstrap")
      return { body: { consent_region: "US-CA", consent_mode: mode, gpc: false, tracing: t } };
    if (r.url.startsWith("https://api.example.com") || r.url.startsWith("https://other.test"))
      return { body: { ok: true } };
    return undefined;
  });

type OtlpSpan = {
  name: string;
  traceId: string;
  spanId: string;
  parentSpanId?: string;
  kind: number;
};
const exported = (reqs: Req[]) =>
  reqs
    .filter((r) => r.path === "/otlp/v1/traces")
    .flatMap((r) => {
      const b = JSON.parse(r.body as string);
      return b.resourceSpans.flatMap((rs: { scopeSpans: { spans: OtlpSpan[] }[] }) =>
        rs.scopeSpans.flatMap((s) => s.spans),
      );
    });

afterEach(() => {
  tracing._reset();
  vi.restoreAllMocks();
});

const boot = async () => {
  await settle(40);
  await new Promise((r) => setTimeout(r, 10));
  await settle(40);
};

describe("zero-config tracing", () => {
  test("off in the env: the chunk records nothing and patches nothing", async () => {
    const e = edge({ enabled: false });
    const f = globalThis.fetch;
    mk();
    await boot();
    expect(globalThis.fetch).toBe(f);
    expect(tracing.recording()).toBe(false);
    expect(e.reqs.some((r) => r.path === "/otlp/v1/traces")).toBe(false);
  });

  test("tracing: false in init wins over the env", async () => {
    const f = edge().reqs;
    mk({ tracing: false });
    await boot();
    expect(tracing.recording()).toBe(false);
    expect(f.some((r) => r.path === "/otlp/v1/traces")).toBe(false);
  });

  test("fetch and XHR spans; traceparent only on allowed origins and Ket's calls, never its ingest", async () => {
    // happy-dom's XHR goes to the network: a native send that only ends the request, stubbed before the SDK wraps it
    vi.spyOn(XMLHttpRequest.prototype, "send").mockImplementation(function (this: XMLHttpRequest) {
      this.dispatchEvent(new Event("loadend"));
    });
    const e = edge();
    const k = mk();
    await boot();
    expect(tracing.recording()).toBe(true);

    await fetch("https://api.example.com/cart?token=secret");
    await fetch("https://other.test/x");
    // Ket's host is always allowed (a flag evaluation joins the trace), its ingest never
    await fetch("https://ket.test/f/v1/evaluate", { method: "POST", body: "{}" });
    k.track("x");
    await k.flush();

    const api = e.reqs.find((r) => r.url.startsWith("https://api.example.com"));
    const other = e.reqs.find((r) => r.url.startsWith("https://other.test"));
    expect(api?.headers.traceparent).toMatch(/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/);
    expect(other?.headers.traceparent).toBeUndefined();
    const ev = e.reqs.filter((r) => r.path === "/f/v1/evaluate").at(-1);
    expect(ev?.headers.traceparent).toMatch(/^00-/);
    for (const r of e.reqs.filter((x) => x.path.startsWith("/i/v1/")))
      expect(r.headers.traceparent).toBeUndefined();

    const xhr = new XMLHttpRequest();
    xhr.open("GET", "https://api.example.com/x");
    const sent: string[] = [];
    const set = xhr.setRequestHeader.bind(xhr);
    xhr.setRequestHeader = (h: string, v: string) => {
      sent.push(h);
      set(h, v);
    };
    xhr.send();
    expect(sent).toContain("traceparent");

    await tracing.flush();
    const spans = exported(e.reqs);
    const gets = spans.filter((s) => s.name === "HTTP GET");
    expect(gets.length).toBeGreaterThanOrEqual(2);
    expect(gets.every((s) => s.kind === 3)).toBe(true);
    // the propagated header names the span that was exported
    const tp = api?.headers.traceparent?.split("-") ?? [];
    expect(spans.some((s) => s.traceId === tp[1] && s.spanId === tp[2])).toBe(true);

    const body = JSON.parse(e.reqs.find((r) => r.path === "/otlp/v1/traces")?.body as string);
    const attrs = Object.fromEntries(
      body.resourceSpans[0].resource.attributes.map(
        (a: { key: string; value: Record<string, unknown> }) => [a.key, Object.values(a.value)[0]],
      ),
    );
    expect(attrs["service.name"]).toBe("web");
    expect(attrs["telemetry.sdk.name"]).toBe("@ket/js");
    expect(attrs["ket.source"]).toBe("sdk:web");
    expect(attrs["session.id"]).toMatch(/^[0-9a-f-]{36}$/);
    expect(attrs["ket.distinct_id"]).toBeTruthy();
    // the query redaction of pageviews applies to span URLs
    const urls = body.resourceSpans[0].scopeSpans[0].spans.flatMap(
      (s: { attributes: { key: string; value: { stringValue?: string } }[] }) =>
        s.attributes.filter((a) => a.key === "url.full").map((a) => a.value.stringValue),
    );
    expect(urls.join(" ")).not.toContain("secret");
    expect(e.reqs.find((r) => r.path === "/otlp/v1/traces")?.url).toContain("?k=ket_pk_");
  });

  test("nothing is recorded without analytics consent", async () => {
    const e = edge(ON, "opt_in");
    mk();
    await boot();
    expect(tracing.recording()).toBe(false);
    await fetch("https://api.example.com/a");
    await tracing.flush();
    expect(exported(e.reqs)).toEqual([]);
    expect(
      e.reqs.find((r) => r.url.startsWith("https://api.example.com"))?.headers.traceparent,
    ).toBeUndefined();
  });

  test("an unsampled session records nothing", async () => {
    const e = edge({ ...ON, sample: 0 });
    mk();
    await boot();
    expect(tracing.recording()).toBe(false);
    await fetch("https://api.example.com/a");
    expect(exported(e.reqs)).toEqual([]);
  });

  test("SPA routes: a navigation span parents the requests it makes", async () => {
    const e = edge();
    mk();
    await boot();
    history.pushState({}, "", "/next?token=x");
    await fetch("https://api.example.com/next");
    const nav = tracing.active();
    expect(nav).toBeDefined();
    await new Promise((r) => setTimeout(r, 600));
    await tracing.flush();
    const spans = exported(e.reqs);
    const n = spans.find((s) => s.name === "navigation");
    expect(n).toBeDefined();
    expect(spans.find((s) => s.name === "HTTP GET")?.parentSpanId).toBe(n?.spanId);
  });

  test("events inside a span carry $trace_id and $span_id", async () => {
    const e = edge();
    const k = mk();
    await boot();
    tracing.withSpan("checkout", (s) => {
      k.track("checkout_started");
      expect(tracing.traceparent()).toBe(`00-${s.traceId}-${s.spanId}-01`);
    });
    k.track("outside");
    await k.flush();
    const evs = e.kpk().flatMap((f) => f.events);
    const inside = evs.find((x) => x.event === "checkout_started");
    const outside = evs.find((x) => x.event === "outside");
    expect(inside?.properties?.$trace_id).toMatch(/^[0-9a-f]{32}$/);
    expect(inside?.properties?.$span_id).toMatch(/^[0-9a-f]{16}$/);
    expect(outside?.properties?.$trace_id).toBeUndefined();
  });

  test("retryable export failures go back to the queue", async () => {
    let fail = true;
    const e = mockEdge((r) => {
      if (r.path === "/f/v1/bootstrap")
        return { body: { consent_region: null, consent_mode: "opt_out", tracing: ON } };
      if (r.path === "/otlp/v1/traces" && fail) return { status: 503 };
      return undefined;
    });
    mk();
    await boot();
    tracing.startSpan("a").end();
    await tracing.flush();
    fail = false;
    await tracing.flush();
    const names = exported(e.reqs.filter((_, i) => i > 0)).map((s) => s.name);
    expect(names).toContain("a");
  });
});

describe("@ket/js/otel", () => {
  test("useOtelContext: @ket/js reads the active OpenTelemetry span", () => {
    const ctx = { traceId: "4bf92f3577b34da6a3ce929d0e0e4736", spanId: "00f067aa0ba902b7" };
    const undo = useOtelContext({ trace: { getActiveSpan: () => ({ spanContext: () => ctx }) } });
    expect(tracing.traceparent()).toBe(`00-${ctx.traceId}-${ctx.spanId}-01`);
    undo();
    expect(tracing.active()).toBeUndefined();
  });

  test("otlpJson: SDK spans grouped by resource and scope, kinds shifted to OTLP's", () => {
    const res = { attributes: { "service.name": "api" } };
    const span = (name: string, kind: number) => ({
      name,
      kind,
      spanContext: () => ({ traceId: "a".repeat(32), spanId: "b".repeat(16) }),
      parentSpanContext: { spanId: "c".repeat(16) },
      startTime: [1, 5] as [number, number],
      endTime: [2, 0] as [number, number],
      attributes: { "http.route": "/x", n: 2 },
      events: [],
      status: { code: 0 },
      resource: res,
      instrumentationScope: { name: "s", version: "1" },
    });
    const out = otlpJson([span("a", 0), span("b", 2)]) as {
      resourceSpans: { scopeSpans: { scope: unknown; spans: Record<string, unknown>[] }[] }[];
    };
    expect(out.resourceSpans).toHaveLength(1);
    const s = out.resourceSpans[0].scopeSpans[0];
    expect(s.scope).toEqual({ name: "s", version: "1" });
    expect(s.spans.map((x) => x.kind)).toEqual([1, 3]);
    expect(s.spans[0].startTimeUnixNano).toBe("1000000005");
    expect(s.spans[0].parentSpanId).toBe("c".repeat(16));
  });

  test("ketOtlpExporter posts to the receiver with the key", async () => {
    const e = mockEdge();
    const ex = ketOtlpExporter({ host: "https://ket.test/", key: "ket_sk_x" });
    const r = await new Promise<{ code: number }>((ok) => ex.export([], ok));
    expect(r.code).toBe(0);
    expect(e.reqs[0].url).toBe("https://ket.test/otlp/v1/traces");
    expect(e.reqs[0].headers.authorization).toBe("Bearer ket_sk_x");
  });
});
