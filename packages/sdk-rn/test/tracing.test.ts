// @ket/react-native-tracing against a mock Ket (bootstrap + OTLP receiver) and a third-party origin (21 §6.3).
import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type Server } from "node:http";
import { afterEach, beforeEach, test } from "node:test";
import { type KetStorage, KetTracing, type TracingSettings } from "../src/index.ts";

type Got = { path: string; headers: IncomingMessage["headers"]; body: string };
const ON: TracingSettings = { enabled: true, sample: 1, service: "shop-rn", propagate_origins: [] };

let tracing: TracingSettings = ON;
let otlpStatus = 200;
let got: Got[] = [];
let ket: Server;
let other: Server;
let host = "";
let third = "";

const listen = (s: Server) =>
  new Promise<string>((r) =>
    s.listen(0, "127.0.0.1", () => r(`http://127.0.0.1:${(s.address() as { port: number }).port}`)),
  );
const serve = (tag: string) =>
  createServer((req, res) => {
    let body = "";
    req.on("data", (c) => {
      body += c;
    });
    req.on("end", () => {
      got.push({ path: tag + (req.url ?? ""), headers: req.headers, body });
      if (req.url === "/f/v1/bootstrap") return res.end(JSON.stringify({ tracing }));
      if (req.url?.startsWith("/otlp/v1/traces")) res.statusCode = otlpStatus;
      res.end("{}");
    });
  });

beforeEach(async () => {
  tracing = ON;
  otlpStatus = 200;
  got = [];
  ket = serve("");
  other = serve("other:");
  host = await listen(ket);
  third = await listen(other);
});

afterEach(async () => {
  KetTracing.shutdown();
  await new Promise((r) => ket.close(r));
  await new Promise((r) => other.close(r));
});

type Span = {
  name: string;
  parentSpanId?: string;
  spanId: string;
  attributes: { key: string; value: Record<string, unknown> }[];
  events?: { name: string }[];
};
const exports = () => got.filter((g) => g.path.startsWith("/otlp/v1/traces"));
const spans = (): Span[] =>
  exports().flatMap((g) => JSON.parse(g.body).resourceSpans[0].scopeSpans[0].spans as Span[]);
const attr = (s: Span, k: string) =>
  Object.values(s.attributes.find((a) => a.key === k)?.value ?? {})[0];

test("fetch spans with traceparent only for Ket's host and the allowed origins; app start; the resource", async () => {
  tracing = { ...ON, propagate_origins: [] };
  await KetTracing.init({
    key: "ket_pk_1",
    host,
    sessionId: "0190a000-0000-7000-8000-000000000000",
    appVersion: "3.1.0",
  });
  assert.equal(got[0].path, "/f/v1/bootstrap");
  assert.equal(got[0].headers.authorization, "Bearer ket_pk_1");
  await fetch(`${host}/api/cart?token=x`);
  await fetch(`${third}/x`);
  await KetTracing.flush();
  const cart = got.find((g) => g.path === "/api/cart?token=x");
  assert.match(String(cart?.headers.traceparent), /^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/);
  assert.equal(got.find((g) => g.path === "other:/x")?.headers.traceparent, undefined);

  const s = spans();
  assert.deepEqual(s.map((x) => x.name).sort(), ["HTTP GET", "HTTP GET", "app_start.cold"]);
  const get = s.find((x) => attr(x, "url.full") === `${host}/api/cart`);
  assert.equal(attr(get as Span, "http.response.status_code"), "200");
  assert.equal(String(cart?.headers.traceparent).split("-")[2], get?.spanId);
  assert.ok(exports()[0].path.endsWith("?k=ket_pk_1"));
  const res = JSON.stringify(JSON.parse(exports()[0].body).resourceSpans[0].resource);
  for (const x of ["sdk:react-native", "shop-rn", "3.1.0", "0190a000-0000-7000-8000-000000000000"])
    assert.ok(res.includes(x), x);
  // the export and the bootstrap are never traced
  assert.equal(exports()[0].headers.traceparent, undefined);
});

test("off in the env, in the options, or without consent: nothing recorded, fetch restored", async () => {
  const f = globalThis.fetch;
  tracing = { enabled: false };
  await KetTracing.init({ key: "k", host });
  assert.equal(globalThis.fetch, f);
  await fetch(`${host}/a`);
  assert.equal(exports().length, 0);

  await KetTracing.init({ key: "k", host, tracing: false });
  assert.equal(globalThis.fetch, f);

  tracing = ON;
  await KetTracing.init({ key: "k", host, consent: () => false });
  await fetch(`${host}/a`);
  await KetTracing.flush();
  assert.equal(exports().length, 0);
});

test("a batch Ket could not take waits in storage and goes first on the next start", async () => {
  const m = new Map<string, string>();
  const storage: KetStorage = {
    getItem: async (k) => m.get(k) ?? null,
    setItem: async (k, v) => {
      m.set(k, v);
    },
    removeItem: async (k) => {
      m.delete(k);
    },
  };
  otlpStatus = 503;
  await KetTracing.init({ key: "k", host, storage });
  KetTracing.startSpan("offline").end();
  await KetTracing.flush();
  assert.equal(m.size, 1);
  KetTracing.shutdown();

  otlpStatus = 200;
  got = [];
  await KetTracing.init({ key: "k", host, storage });
  assert.ok(spans().some((s) => s.name === "offline"));
  assert.equal(m.size, 0);
});

test("navigation spans, XHR spans and JS errors as exception events", async () => {
  // a fake XMLHttpRequest and ErrorUtils, as React Native provides them
  const sent: Record<string, string>[] = [];
  class Xhr {
    h: Record<string, string> = {};
    status = 0;
    l?: () => void;
    open() {}
    setRequestHeader(k: string, v: string) {
      this.h[k] = v;
    }
    addEventListener(_: string, cb: () => void) {
      this.l = cb;
    }
    send() {
      sent.push(this.h);
      this.status = 204;
      this.l?.();
    }
  }
  const g = globalThis as Record<string, unknown>;
  g.XMLHttpRequest = Xhr;
  let handler: ((e: Error, fatal?: boolean) => void) | undefined;
  g.ErrorUtils = {
    getGlobalHandler: () => undefined,
    setGlobalHandler: (h: typeof handler) => {
      handler = h;
    },
  };
  const ls: Record<string, () => void> = {};
  let route = "Home";
  const nav = {
    addListener: (t: string, cb: () => void) => {
      ls[t] = cb;
      return () => delete ls[t];
    },
    getCurrentRoute: () => ({ name: route }),
  };
  try {
    await KetTracing.init({ key: "k", host });
    KetTracing.navigationIntegration(nav);
    ls.__unsafe_action__();
    route = "Cart";
    ls.state();
    const x = new Xhr() as unknown as XMLHttpRequest;
    x.open("POST", `${host}/api/order`);
    x.send();
    handler?.(new TypeError("boom"), false);
    await KetTracing.flush();
    assert.match(sent[0].traceparent, /^00-/);
    const s = spans();
    const n = s.find((y) => y.name === "navigation") as Span;
    assert.equal(attr(n, "screen.name"), "Cart");
    assert.equal(attr(n, "screen.previous"), "Home");
    assert.equal(
      attr(s.find((y) => y.name === "HTTP POST") as Span, "http.response.status_code"),
      "204",
    );
    assert.equal(s.find((y) => y.name === "error")?.events?.[0].name, "exception");
  } finally {
    delete g.XMLHttpRequest;
    delete g.ErrorUtils;
  }
});
