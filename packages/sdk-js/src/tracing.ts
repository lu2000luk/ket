// Zero-config browser tracing (21 §6.2): Ket's own small tracer, a lazy chunk the core loads once the bootstrap
// says `tracing.enabled` (`init(key, {tracing: false})` never loads it). Spans go to the OTLP receiver as OTLP/HTTP
// JSON with the publishable key; nothing is recorded while analytics consent is missing. Also the `@ket/js/tracing`
// entry: `startSpan`, `withSpan`, `traceparent` for app code, sharing this module's state.
import { cleanUrl } from "./autocapture/url.ts";
import type { KetEvent, KetPluginApi, TracingSettings, TracingSwitches } from "./types.ts";
import { LIB_VERSION } from "./util.ts";

type Attrs = Record<string, string | number | boolean>;

/** A span as the tracer keeps it; times are epoch ms (fractional). */
export interface SpanData {
  traceId: string;
  spanId: string;
  parentId?: string;
  name: string;
  /** OTLP SpanKind: 1 internal, 2 server, 3 client. */
  kind: number;
  start: number;
  end?: number;
  attrs: Attrs;
  events: { name: string; time: number; attrs?: Attrs }[];
  error?: boolean;
}

export interface Span {
  readonly traceId: string;
  readonly spanId: string;
  setAttribute(k: string, v: string | number | boolean): void;
  addEvent(name: string, attrs?: Attrs): void;
  /** Marks the span failed (OTLP status code 2). */
  fail(): void;
  end(at?: number): void;
}

/** `{traceId, spanId}` of the span a call is made in. */
export interface Ctx {
  traceId: string;
  spanId: string;
}

const MAX_SPANS = 300;
const MAX_RESOURCES = 50;
const FLUSH_AT = 50;
const FLUSH_MS = 5_000;
const NAV_MAX = 10_000;
const IDLE_MS = 500;

const g = globalThis as unknown as Window & typeof globalThis;
const hex = (n: number) =>
  Array.from(crypto.getRandomValues(new Uint8Array(n)), (b) =>
    b.toString(16).padStart(2, "0"),
  ).join("");
const t0 = () => (typeof performance !== "undefined" ? performance.timeOrigin : 0);
const now = () =>
  t0() + (typeof performance !== "undefined" ? performance.now() : Date.now() - t0());
/** Epoch ms → OTLP unix nanos as a decimal string, keeping sub-ms digits. */
export const nanos = (ms: number) => {
  const whole = Math.floor(ms);
  return `${whole}${String(Math.round((ms - whole) * 1e6)).padStart(6, "0")}`;
};

let api: KetPluginApi | undefined;
let conf: TracingSettings & { browser: TracingSwitches } = { enabled: false, browser: {} };
let sampled = false;
let queue: SpanData[] = [];
let count = 0;
let resources = 0;
let timer: ReturnType<typeof setTimeout> | undefined;
let backoff = 0;
let cur: Ctx | undefined;
let act: Ctx | undefined;
let nav: Span | undefined;
let inflight = 0;
let idleTimer: ReturnType<typeof setTimeout> | undefined;
let provider: (() => Ctx | undefined) | undefined;
let origins: RegExp[] = [];
let started = false;
let pageSpan: Ctx | undefined;
/** Restores what `start` patched (tests). */
const undo: (() => void)[] = [];
const on = (t: string, f: EventListener, o?: AddEventListenerOptions) => {
  addEventListener(t, f, o);
  undo.push(() => removeEventListener(t, f, o));
};

/** Recording now: started, sampled and analytics consent given. */
export const recording = () => !!api && sampled && api.state().consent === "granted";

/** The span app code, an interaction or a route change made active, or OpenTelemetry's (via `@ket/js/otel`). */
export const active = (): Ctx | undefined => provider?.() ?? cur ?? act ?? (nav as Ctx | undefined);

/** The W3C `traceparent` of the active span, for a request made now. */
export const traceparent = (c = active()): string | undefined =>
  c && `00-${c.traceId}-${c.spanId}-01`;

/** Reads the active context from somewhere else (OpenTelemetry JS); `undefined` restores Ket's own. */
export const setContextProvider = (p?: () => Ctx | undefined) => {
  provider = p;
};

/** Starts a span under `parent` (default: the active span; `null` starts a new trace). */
export function startSpan(
  name: string,
  attrs: Attrs = {},
  parent?: Ctx | null,
  kind = 1,
  start = now(),
): Span {
  const p = parent === undefined ? active() : parent;
  const d: SpanData = {
    traceId: p?.traceId ?? hex(16),
    spanId: hex(8),
    parentId: p?.spanId,
    name,
    kind,
    start,
    attrs: { ...attrs },
    events: [],
  };
  return {
    traceId: d.traceId,
    spanId: d.spanId,
    setAttribute: (k, v) => {
      d.attrs[k] = v;
    },
    addEvent: (n, a) => {
      d.events.push({ name: n, time: now(), attrs: a });
    },
    fail: () => {
      d.error = true;
    },
    end: (at = now()) => {
      if (d.end !== undefined) return;
      d.end = at;
      record(d);
    },
  };
}

/** Runs `fn` with a new span active; the span ends when `fn` returns or its promise settles. */
export function withSpan<T>(name: string, fn: (span: Span) => T, attrs?: Attrs): T {
  const s = startSpan(name, attrs);
  const prev = cur;
  cur = s;
  try {
    const r = fn(s);
    if (r instanceof Promise)
      return r.then(
        (v) => {
          s.end();
          return v;
        },
        (e) => {
          s.fail();
          s.end();
          throw e;
        },
      ) as T;
    s.end();
    return r;
  } catch (e) {
    s.fail();
    s.end();
    throw e;
  } finally {
    cur = prev;
  }
}

const record = (d: SpanData) => {
  if (!recording() || count >= MAX_SPANS) return;
  count++;
  queue.push(d);
  if (queue.length >= FLUSH_AT) void flush();
  else timer ??= setTimeout(() => void flush(), FLUSH_MS);
};

// ---- export ------------------------------------------------------------------------------------------------------

const val = (v: unknown) =>
  typeof v === "number"
    ? Number.isInteger(v)
      ? { intValue: String(v) }
      : { doubleValue: v }
    : typeof v === "boolean"
      ? { boolValue: v }
      : { stringValue: String(v) };
export const kv = (a: Record<string, unknown>) =>
  Object.entries(a)
    .filter(([, v]) => v !== undefined && v !== null && v !== "")
    .map(([key, v]) => ({ key, value: val(v) }));

/** The 21 §6.1 resource attributes of this page's spans. */
export const resource = (a: KetPluginApi, service?: string | null): Record<string, unknown> => {
  const s = a.state();
  const o = a.options;
  const t = typeof o.tracing === "object" ? o.tracing : {};
  return {
    "service.name": t.service ?? service ?? o.client ?? (g.location?.hostname || "web"),
    "service.version": o.appVersion,
    "deployment.environment.name": o.environment,
    "telemetry.sdk.name": "@ket/js",
    "telemetry.sdk.language": "webjs",
    "telemetry.sdk.version": LIB_VERSION,
    "ket.source": "sdk:web",
    "session.id": s.sessionId,
    "ket.distinct_id": s.anonymousId,
    "user.id": s.appUserId ?? undefined,
  };
};

/** One OTLP/HTTP JSON `ExportTraceServiceRequest` for `spans`. */
export const otlpBody = (res: Record<string, unknown>, spans: SpanData[]) => ({
  resourceSpans: [
    {
      resource: { attributes: kv(res) },
      scopeSpans: [
        {
          scope: { name: "@ket/js", version: LIB_VERSION },
          spans: spans.map((d) => ({
            traceId: d.traceId,
            spanId: d.spanId,
            ...(d.parentId ? { parentSpanId: d.parentId } : {}),
            name: d.name,
            kind: d.kind,
            startTimeUnixNano: nanos(d.start),
            endTimeUnixNano: nanos(d.end ?? d.start),
            attributes: kv(d.attrs),
            events: d.events.map((e) => ({
              name: e.name,
              timeUnixNano: nanos(e.time),
              attributes: kv(e.attrs ?? {}),
            })),
            status: { code: d.error ? 2 : 0 },
          })),
        },
      ],
    },
  ],
});

let exportUrl = "";

/** Sends the queue (`keepalive` on page hide); retryable failures go back to the queue with backoff. */
export async function flush(hide = false): Promise<void> {
  clearTimeout(timer);
  timer = undefined;
  if (!api || !queue.length) return;
  const spans = queue.splice(0, 500);
  if (!recording()) return;
  try {
    const res = await fetch(exportUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(otlpBody(resource(api, conf.service), spans)),
      keepalive: hide,
    });
    if (res.status === 429 || res.status >= 500) throw res.status;
    backoff = 0;
  } catch (e) {
    api.log("tracing export failed", e);
    if (hide) return;
    queue = spans.concat(queue).slice(0, MAX_SPANS);
    backoff = Math.min(300_000, (backoff || 1000) * 2);
    timer = setTimeout(() => void flush(), backoff);
  }
}

// ---- propagation -------------------------------------------------------------------------------------------------

const originRe = (o: string) =>
  new RegExp(
    `^${o.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace("*\\.", "([a-z0-9-]+\\.)+")}$`,
    "i",
  );

/** Whether a request to `url` gets `traceparent`: the page itself ("self"), Ket's host, or a listed origin. */
export const allowed = (url: string): boolean => {
  try {
    const o = new URL(url, g.location?.href).origin;
    return origins.some((r) => r.test(o));
  } catch {
    return false;
  }
};

/** Ket's own batched ingest flush and the span export are not part of a customer operation (21 §6.5). */
const own = (url: string) => {
  try {
    const u = new URL(url, g.location?.href);
    return (
      u.origin === new URL(api?.state().host ?? "", g.location?.href).origin &&
      (/^\/(i|otlp)\/v1\//.test(u.pathname) || u.pathname === "/f/v1/bootstrap")
    );
  } catch {
    return false;
  }
};

const busy = (d: number) => {
  inflight += d;
  clearTimeout(idleTimer);
  if (inflight <= 0 && nav) {
    const n = nav;
    idleTimer = setTimeout(() => n === nav && endNav(), IDLE_MS);
  }
};

/** A client span for a request; `inject` adds the headers when its origin is allowed. */
const client = (method: string, url: string, inject: (k: string, v: string) => void) => {
  if (!recording() || own(url)) return;
  const s = startSpan(
    `HTTP ${method.toUpperCase()}`,
    { "http.request.method": method.toUpperCase(), "url.full": cleanUrl(url) },
    undefined,
    3,
  );
  if (allowed(url)) {
    inject("traceparent", traceparent(s) as string);
  }
  busy(1);
  return (status: number, size?: number) => {
    if (status) s.setAttribute("http.response.status_code", status);
    if (size) s.setAttribute("http.response.body.size", size);
    if (!status || status >= 500) s.fail();
    s.end();
    busy(-1);
  };
};

const patchFetch = () => {
  const orig = g.fetch;
  if (!orig) return;
  undo.push(() => {
    g.fetch = orig;
  });
  g.fetch = function (this: unknown, input: RequestInfo | URL, init?: RequestInit) {
    const req = typeof Request !== "undefined" && input instanceof Request ? input : undefined;
    const url = req ? req.url : String(input);
    const headers = new Headers(init?.headers ?? req?.headers);
    let set = false;
    const done = client(init?.method ?? req?.method ?? "GET", url, (k, v) => {
      if (!headers.has(k)) {
        headers.set(k, v);
        set = true;
      }
    });
    const p = orig.call(
      this,
      input,
      set ? { ...init, headers: Object.fromEntries(headers) } : init,
    ) as Promise<Response>;
    if (done)
      p.then(
        (r) => done(r.status, Number(r.headers.get("content-length")) || undefined),
        () => done(0),
      );
    return p;
  } as typeof fetch;
};

const patchXhr = () => {
  const X = g.XMLHttpRequest?.prototype;
  if (!X) return;
  const open = X.open;
  const send = X.send;
  undo.push(() => {
    X.open = open;
    X.send = send;
  });
  type T = XMLHttpRequest & { __k?: [string, string] };
  X.open = function (this: T, m: string, u: string | URL, ...rest: unknown[]) {
    this.__k = [m, String(u)];
    return (open as (...a: unknown[]) => void).call(this, m, u, ...rest);
  } as typeof X.open;
  X.send = function (this: T, body?: Document | XMLHttpRequestBodyInit | null) {
    const k = this.__k;
    const done = k && client(k[0], k[1], (h, v) => this.setRequestHeader(h, v));
    if (done) this.addEventListener("loadend", () => done(this.status), { once: true });
    return send.call(this, body);
  };
};

// ---- page, routes, vitals, interactions --------------------------------------------------------------------------

const at = (ms: number) => t0() + ms;

const pageLoad = () => {
  const n = performance.getEntriesByType?.("navigation")[0] as
    | PerformanceNavigationTiming
    | undefined;
  if (!n?.loadEventEnd) return;
  const root = startSpan(
    "documentLoad",
    { "url.full": cleanUrl(location.href), "http.response.status_code": n.responseStatus || 0 },
    null,
    1,
    at(0),
  );
  pageSpan = root;
  const part = (name: string, a: number, b: number) => {
    if (a > 0 && b >= a) startSpan(name, {}, root, 1, at(a)).end(at(b));
  };
  part("dns", n.domainLookupStart, n.domainLookupEnd);
  part("connect", n.connectStart, n.connectEnd);
  part("tls", n.secureConnectionStart, n.connectEnd);
  part("request", n.requestStart, n.responseStart);
  part("response", n.responseStart, n.responseEnd);
  part("dom_interactive", n.responseEnd, n.domInteractive);
  part("dom_complete", n.domInteractive, n.domComplete);
  part("load", n.loadEventStart, n.loadEventEnd);
  vital("TTFB", n.responseStart);
  if (conf.browser.resources)
    for (const r of performance.getEntriesByType("resource") as PerformanceResourceTiming[]) {
      if (resources >= MAX_RESOURCES) break;
      if (!["script", "link", "css", "img"].includes(r.initiatorType)) continue;
      resources++;
      startSpan(
        "resource",
        {
          "url.full": cleanUrl(r.name),
          "resource.type": r.initiatorType,
          "http.response.body.size": r.transferSize,
        },
        root,
        1,
        at(r.startTime),
      ).end(at(r.responseEnd));
    }
  root.end(at(n.loadEventEnd));
};

/** A web vital: an attribute and event on the page span's trace, and a zero-duration `web_vital.<name>` span. */
const vital = (name: string, value: number) => {
  if (conf.browser.vitals === false || !(value >= 0)) return;
  const s = startSpan(
    `web_vital.${name}`,
    { "web_vital.name": name, "web_vital.value": value },
    pageSpan ?? null,
  );
  s.addEvent("web_vital", { name, value });
  s.end();
};

const observe = (type: string, cb: (e: PerformanceEntry[]) => void, opts: object = {}) => {
  try {
    new PerformanceObserver((l) => cb(l.getEntries())).observe({ type, buffered: true, ...opts });
  } catch {
    // Not supported here.
  }
};

const vitals = () => {
  let lcp = -1;
  let cls = 0;
  let inp = -1;
  observe("paint", (es) => {
    for (const e of es) if (e.name === "first-contentful-paint") vital("FCP", e.startTime);
  });
  observe("largest-contentful-paint", (es) => {
    lcp = es[es.length - 1].startTime;
  });
  observe("layout-shift", (es) => {
    for (const e of es as (PerformanceEntry & { value: number; hadRecentInput: boolean })[])
      if (!e.hadRecentInput) cls += e.value;
  });
  observe(
    "event",
    (es) => {
      for (const e of es as (PerformanceEntry & { interactionId?: number })[])
        if (e.interactionId) inp = Math.max(inp, e.duration);
    },
    { durationThreshold: 40 },
  );
  api?.onHide(() => {
    if (lcp >= 0) vital("LCP", lcp);
    vital("CLS", cls);
    if (inp >= 0) vital("INP", inp);
    lcp = inp = -1;
  });
};

const endNav = () => {
  nav?.end();
  nav = undefined;
};

const routes = () => {
  const H = g.history;
  if (!H) return;
  let from = location.href;
  const go = () => {
    const to = location.href;
    if (to === from) return;
    endNav();
    count = 0;
    const s = startSpan(
      "navigation",
      { "url.full": cleanUrl(to), "url.from": cleanUrl(from) },
      null,
    );
    from = to;
    nav = s;
    setTimeout(() => s === nav && endNav(), NAV_MAX);
    busy(0);
  };
  for (const m of ["pushState", "replaceState"] as const) {
    const orig = H[m];
    undo.push(() => {
      H[m] = orig;
    });
    H[m] = function (this: History, ...a: Parameters<History["pushState"]>) {
      const r = orig.apply(this, a);
      go();
      return r;
    };
  }
  on("popstate", go);
};

const interactions = () => {
  for (const type of ["click", "keydown"])
    on(
      type,
      (e) => {
        const t = e.target as Element | null;
        const s = startSpan(`interaction.${type}`, {
          "event.type": type,
          ...(t?.tagName ? { "target.tag": t.tagName.toLowerCase() } : {}),
          ...(t?.id ? { "target.id": t.id } : {}),
        });
        act = s;
        // the fetches the handler starts in this task and the next 100 ms belong to the interaction
        setTimeout(() => {
          if (act === s) act = undefined;
          s.end();
        }, 100);
      },
      { capture: true, passive: true },
    );
};

const longTasks = () =>
  observe("longtask", (es) => {
    for (const e of es)
      startSpan("long_task", { duration_ms: e.duration }, undefined, 1, at(e.startTime)).end(
        at(e.startTime + e.duration),
      );
  });

/** `$trace_id` / `$span_id` on events tracked inside an active span (21 §6.1). */
const stamp = (e: KetEvent) => {
  const c = recording() && conf.event_trace_ids !== false ? active() : undefined;
  if (c && e.properties) {
    e.properties.$trace_id = c.traceId;
    e.properties.$span_id = c.spanId;
  }
};

/**
 * Called by the core once the bootstrap is in (`boot` is null when it was not fetched, e.g. a fixed consent mode:
 * the settings are fetched here). Installs the instrumentations the env and `init` options allow.
 */
export async function start(
  a: KetPluginApi,
  boot?: { tracing?: TracingSettings } | null,
): Promise<void> {
  if (started || typeof window === "undefined") return;
  const st = a.state();
  let t = boot?.tracing;
  // opted out: no request to Ket for the settings until consent comes
  if (!boot && st.consent === "denied") {
    const off = a.ket.consent.onChange(() => {
      if (a.state().consent === "denied") return;
      off();
      void start(a, boot);
    });
    return;
  }
  if (!boot)
    try {
      const r = await fetch(`${st.host}/f/v1/bootstrap`, {
        headers: { authorization: `Bearer ${st.key}` },
      });
      t = r.ok ? (await r.json()).tracing : undefined;
    } catch (e) {
      a.log("tracing settings unavailable", e);
    }
  if (!t?.enabled || started) return;
  started = true;
  const o = a.options.tracing;
  conf = { ...t, browser: { ...t.browser, ...(typeof o === "object" ? o : {}) } };
  api = a;
  // per session, the same bucket as sampleRate (02 §14.3)
  sampled = Number.parseInt(st.sessionId.slice(-8), 16) / 2 ** 32 < (t.sample ?? 1);
  const host = new URL(st.host, location.href).origin;
  exportUrl = `${host}${t.otlp ?? "/otlp/v1/traces"}?k=${encodeURIComponent(st.key)}`;
  origins = [
    host,
    ...(t.propagate_origins ?? ["self"]).map((x) => (x === "self" ? location.origin : x)),
  ].map(originRe);
  a.ket.consent.onChange(() => {
    if (!recording()) queue = [];
  });
  a.onEvent(stamp);
  const b = conf.browser;
  if (b.fetch !== false) patchFetch();
  if (b.xhr !== false) patchXhr();
  if (b.routes !== false) routes();
  if (b.vitals !== false) vitals();
  if (b.interactions) interactions();
  if (b.long_tasks) longTasks();
  // after the vitals' own hide callback, so LCP, CLS and INP leave with the last flush
  a.onHide(() => {
    endNav();
    void flush(true);
  });
  if (b.page_load !== false) {
    if (document.readyState === "complete") setTimeout(pageLoad);
    else on("load", () => setTimeout(pageLoad), { once: true });
  }
}

/** Test hook: undoes the patches and forgets everything. */
export const _reset = () => {
  for (const u of undo.splice(0)) u();
  api = undefined;
  started = false;
  queue = [];
  count = resources = backoff = inflight = 0;
  cur = act = nav = pageSpan = provider = undefined;
  clearTimeout(timer);
  timer = undefined;
};
