// @ket/react-native-tracing (plan 21 §6.3): zero-config tracing for React Native, standalone until the full SDK (#45)
// absorbs it. Settings from GET /f/v1/bootstrap with the publishable key; spans to the OTLP receiver as OTLP/HTTP JSON;
// a batch Ket could not take waits in `storage` (AsyncStorage-compatible) and goes first on the next start.

/** AsyncStorage-compatible. */
export interface KetStorage {
  getItem(key: string): Promise<string | null>;
  setItem(key: string, value: string): Promise<void>;
  removeItem(key: string): Promise<void>;
}

export interface KetTracingOptions {
  /** The publishable key (`ket_pk_...`). */
  key: string;
  host: string;
  /** The Ket session id (the sampling bucket); a new one per init otherwise. */
  sessionId?: string;
  distinctId?: string;
  userId?: string;
  /** `service.name` (default the key's client from the env settings). */
  service?: string;
  appVersion?: string;
  environment?: string;
  storage?: KetStorage;
  /** Analytics consent: nothing is recorded while it answers false (02 §14.2). */
  consent?: () => boolean;
  /** false turns tracing off whatever the env says. */
  tracing?: boolean;
  /** When the app process started (ms); default the native module's value, else when this module loaded. */
  appStartTime?: number;
}

export interface TracingSettings {
  enabled?: boolean;
  sample?: number;
  propagate_origins?: string[];
  mobile?: { app_start?: boolean; screens?: boolean; http?: boolean; frames?: boolean };
  service?: string;
  otlp?: string;
}

type Attr = string | number | boolean;
interface SpanData {
  traceId: string;
  spanId: string;
  parentId?: string;
  name: string;
  kind: number;
  start: number;
  end?: number;
  attrs: Record<string, Attr | undefined>;
  events: { name: string; time: number; attrs: Record<string, Attr | undefined> }[];
  error?: boolean;
  part?: string;
}

export interface KetSpan {
  readonly traceId: string;
  readonly spanId: string;
  setAttribute(key: string, value: Attr): void;
  addEvent(name: string, attrs?: Record<string, Attr>): void;
  fail(): void;
  traceparent(): string;
  end(at?: number): void;
}

const MAX_SPANS = 300;
const FLUSH_AT = 50;
const FLUSH_MS = 5000;
const MAX_STORED = 20;
const VERSION = "0.1.0";
const loadedAt = Date.now();

// biome-ignore lint/suspicious/noExplicitAny: the React Native globals (fetch, XMLHttpRequest, ErrorUtils) are untyped here
const g = globalThis as Record<string, any>;
let o: KetTracingOptions | null = null;
let settings: TracingSettings | null = null;
let on = false;
let sampled = true;
let session = "";
let origins: RegExp[] = [];
let buf: SpanData[] = [];
let timer: ReturnType<typeof setTimeout> | undefined;
let attempt = 0;
let active: KetSpan | undefined;
let appStart: KetSpan | undefined;
const undo: (() => void)[] = [];

const hex = (bytes: number) => {
  let s = "";
  do {
    s = "";
    for (let i = 0; i < bytes; i++)
      s += Math.floor(Math.random() * 256)
        .toString(16)
        .padStart(2, "0");
  } while (/^0+$/.test(s));
  return s;
};
const uuid = () => {
  const h = hex(16);
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
};
const storeKey = () => `ket:${o?.key}:traces`;
const now = () => Date.now();
const recording = () => on && sampled && (o?.consent?.() ?? true);
const part = (p?: string) =>
  !p || (settings?.mobile as Record<string, boolean> | undefined)?.[p] !== false;

const originOf = (url: string) => {
  try {
    return new URL(url).origin.toLowerCase();
  } catch {
    return "";
  }
};
// `https://*.example.com` matches any subdomain (21 §6.1)
const originRe = (x: string) =>
  new RegExp(
    `^${x
      .replace(/\/+$/, "")
      .toLowerCase()
      .split("*.")
      .map((s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
      .join("(?:[a-z0-9-]+\\.)+")}$`,
  );

/** Requests to Ket's ingest, trace and bootstrap endpoints are never traced. */
const own = (url: string) =>
  !!o && url.startsWith(o.host) && /\/(i\/v1\/|otlp\/v1\/|f\/v1\/bootstrap)/.test(url);
const allowed = (url: string) => {
  const x = originOf(url);
  return !!x && origins.some((r) => r.test(x));
};

export function startSpan(
  name: string,
  attrs: Record<string, Attr | undefined> = {},
  parent: KetSpan | null | undefined = active,
  kind = 1,
  start = now(),
  p?: string,
): KetSpan {
  const d: SpanData = {
    traceId: parent?.traceId ?? hex(16),
    spanId: hex(8),
    parentId: parent?.spanId,
    name,
    kind,
    start,
    attrs: { ...attrs },
    events: [],
    part: p,
  };
  return {
    traceId: d.traceId,
    spanId: d.spanId,
    setAttribute: (k, v) => {
      d.attrs[k] = v;
    },
    addEvent: (n, a = {}) => {
      d.events.push({ name: n, time: now(), attrs: a });
    },
    fail: () => {
      d.error = true;
    },
    traceparent: () => `00-${d.traceId}-${d.spanId}-01`,
    end: (at = now()) => {
      if (d.end !== undefined) return;
      d.end = at;
      record(d);
    },
  };
}

/** Runs `fn` with a new span active; it ends when `fn` returns or its promise settles. */
export function withSpan<T>(name: string, fn: (s: KetSpan) => T, attrs?: Record<string, Attr>): T {
  const s = startSpan(name, attrs);
  const prev = active;
  active = s;
  const done = () => {
    s.end();
  };
  try {
    const r = fn(s);
    if (r instanceof Promise)
      return r.then(
        (v) => {
          done();
          return v;
        },
        (e) => {
          s.fail();
          done();
          throw e;
        },
      ) as T;
    done();
    return r;
  } catch (e) {
    s.fail();
    done();
    throw e;
  } finally {
    active = prev;
  }
}

function record(d: SpanData) {
  if (!o || (settings && !recording()) || (!settings && o.consent && !o.consent())) return;
  if (buf.length >= MAX_SPANS) buf.shift();
  buf.push(d);
  if (buf.length >= FLUSH_AT) void flush();
  else if (!timer) timer = setTimeout(() => void flush(), FLUSH_MS);
}

const kv = (a: Record<string, Attr | undefined>) =>
  Object.entries(a)
    .filter(([, v]) => v !== undefined && v !== null)
    .map(([key, v]) => ({
      key,
      value:
        typeof v === "boolean"
          ? { boolValue: v }
          : typeof v === "number"
            ? Number.isInteger(v)
              ? { intValue: String(v) }
              : { doubleValue: v }
            : { stringValue: String(v) },
    }));
const nanos = (ms: number) => `${Math.round(ms * 1000)}000`;

function body(spans: SpanData[]): string {
  const resource = {
    "service.name": o?.service ?? settings?.service ?? "react-native-app",
    "service.version": o?.appVersion,
    "deployment.environment.name": o?.environment,
    "telemetry.sdk.name": "@ket/react-native-tracing",
    "telemetry.sdk.language": "javascript",
    "telemetry.sdk.version": VERSION,
    "ket.source": "sdk:react-native",
    "session.id": session,
    "ket.distinct_id": o?.userId ?? o?.distinctId,
    "user.id": o?.userId,
    "os.name": g.Platform?.OS,
  };
  return JSON.stringify({
    resourceSpans: [
      {
        resource: { attributes: kv(resource) },
        scopeSpans: [
          {
            scope: { name: "@ket/react-native-tracing", version: VERSION },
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
                attributes: kv(e.attrs),
              })),
              ...(d.error ? { status: { code: 2 } } : {}),
            })),
          },
        ],
      },
    ],
  });
}

// the original fetch: the export must not trace itself
let rawFetch: typeof fetch = (...a) => g.fetch(...a);

/** true when the batch is done with (sent, or rejected for good); false when it should wait and retry (02 §4.13). */
async function send(b: string): Promise<boolean> {
  if (!o) return true;
  let status = 0;
  try {
    const r = await rawFetch(
      `${o.host}${settings?.otlp ?? "/otlp/v1/traces"}?k=${encodeURIComponent(o.key)}`,
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: b,
      },
    );
    status = r.status;
  } catch {
    status = 0;
  }
  if (
    (status >= 200 && status < 300) ||
    (status >= 400 && status < 500 && status !== 408 && status !== 429)
  ) {
    attempt = 0;
    return true;
  }
  const delay = Math.min(300_000, 1000 * 2 ** Math.min(attempt++, 8));
  setTimeout(() => void sendStored(), delay * (0.5 + Math.random() / 2));
  return false;
}

async function stored(): Promise<string[]> {
  try {
    const v = await o?.storage?.getItem(storeKey());
    return v ? (JSON.parse(v) as string[]) : [];
  } catch {
    return [];
  }
}

async function store(b: string) {
  if (!o?.storage) return;
  const l = [...(await stored()), b].slice(-MAX_STORED);
  await o.storage.setItem(storeKey(), JSON.stringify(l)).catch(() => {});
}

async function sendStored() {
  const l = await stored();
  if (!l.length) return;
  await o?.storage?.removeItem(storeKey()).catch(() => {});
  for (let n = 0; n < l.length; n++) {
    if (!(await send(l[n]))) {
      for (const rest of l.slice(n)) await store(rest);
      return;
    }
  }
}

/** Sends the recorded spans now (once the env's settings are in). */
export async function flush(): Promise<void> {
  clearTimeout(timer);
  timer = undefined;
  if (!settings || !on) return;
  const spans = buf.filter((d) => d.end !== undefined && part(d.part));
  buf = [];
  if (!spans.length || !sampled) return;
  const b = body(spans);
  if (!(await send(b))) await store(b);
}

// ---- automatic instrumentation ---------------------------------------------------------------------------------

function client(method: string, url: string, set: (k: string, v: string) => void) {
  if (!o || own(url) || !part("http") || (settings && !recording())) return null;
  const s = startSpan(
    `HTTP ${method.toUpperCase()}`,
    { "http.request.method": method.toUpperCase(), "url.full": url.split("?")[0] },
    active,
    3,
    now(),
    "http",
  );
  if (allowed(url)) set("traceparent", s.traceparent());
  return (status: number) => {
    s.setAttribute("http.response.status_code", status);
    if (!status || status >= 500) s.fail();
    s.end();
  };
}

function patchFetch() {
  const f = g.fetch as typeof fetch | undefined;
  if (!f) return;
  rawFetch = f;
  undo.push(() => {
    g.fetch = f;
  });
  g.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const method =
      init?.method ?? (typeof input === "object" && "method" in input ? input.method : "GET");
    const headers: Record<string, string> = {};
    new Headers(
      init?.headers ??
        (typeof input === "object" && "headers" in input ? input.headers : undefined),
    ).forEach((v, k) => {
      headers[k] = v;
    });
    const done = client(method, url, (k, v) => {
      headers[k] = v;
    });
    if (!done) return f(input, init);
    return f(input, { ...init, headers }).then(
      (r) => {
        done(r.status);
        return r;
      },
      (e) => {
        done(0);
        throw e;
      },
    );
  }) as typeof fetch;
}

function patchXhr() {
  const X = g.XMLHttpRequest?.prototype;
  if (!X) return;
  const open = X.open;
  const send = X.send;
  undo.push(() => {
    X.open = open;
    X.send = send;
  });
  type X = XMLHttpRequest & { __ket?: [string, string] };
  X.open = function (this: X, m: string, u: string, ...rest: unknown[]) {
    this.__ket = [m, String(u)];
    return open.call(this, m, u, ...rest);
  };
  X.send = function (this: X, b?: unknown) {
    const k = this.__ket;
    const done = k && client(k[0], k[1], (h, v) => this.setRequestHeader(h, v));
    if (done) this.addEventListener("loadend", () => done(this.status), { once: true });
    return send.call(this, b);
  };
}

/** JS errors become `exception` events on the active span (or an `error` span). */
function patchErrors() {
  const eu = g.ErrorUtils;
  if (!eu?.setGlobalHandler) return;
  const prev = eu.getGlobalHandler?.();
  undo.push(() => eu.setGlobalHandler(prev));
  eu.setGlobalHandler((e: Error, fatal?: boolean) => {
    const a = {
      "exception.type": e?.name ?? "Error",
      "exception.message": String(e?.message ?? e),
      "exception.stacktrace": e?.stack,
      "exception.escaped": !!fatal,
    } as Record<string, Attr>;
    const s = active ?? startSpan("error", {}, null);
    s.addEvent("exception", a);
    s.fail();
    if (!active) s.end();
    if (fatal) void flush();
    prev?.(e, fatal);
  });
}

interface NavRef {
  addListener(type: string, cb: (e?: unknown) => void): () => void;
  getCurrentRoute(): { name: string } | undefined;
}

/** React Navigation: a `navigation` span from each dispatched action to the state it produced (21 §6.3). */
export function navigationIntegration(ref: NavRef): () => void {
  let nav: KetSpan | undefined;
  let from = ref.getCurrentRoute()?.name;
  const a = ref.addListener("__unsafe_action__", () => {
    if (!nav && part("screens"))
      nav = startSpan("navigation", { "screen.previous": from }, null, 1, now(), "screens");
  });
  const s = ref.addListener("state", () => {
    const to = ref.getCurrentRoute()?.name;
    if (nav && to !== from) {
      nav.setAttribute("screen.name", to ?? "");
      nav.end();
    }
    nav = undefined;
    from = to;
  });
  return () => {
    a();
    s();
  };
}

// ---- init ------------------------------------------------------------------------------------------------------

async function bootstrap(): Promise<TracingSettings | null> {
  try {
    const r = await rawFetch(`${o?.host}/f/v1/bootstrap`, {
      headers: { authorization: `Bearer ${o?.key}` },
    });
    return r.ok ? (((await r.json()) as { tracing?: TracingSettings }).tracing ?? null) : null;
  } catch {
    return null;
  }
}

/** Starts tracing; resolves once the env's settings are in (the instrumentation is on from the call). */
export async function init(opts: KetTracingOptions, boot?: TracingSettings | null): Promise<void> {
  if (o || opts.tracing === false) return;
  o = { ...opts, host: opts.host.replace(/\/+$/, "") };
  session = opts.sessionId ?? uuid();
  on = true;
  origins = [originRe(originOf(o.host))];
  patchFetch();
  patchXhr();
  patchErrors();
  const native = g.nativeModuleProxy?.KetTracing ?? g.__ketNativeTracing;
  const t0 = opts.appStartTime ?? native?.appStartTime ?? loadedAt;
  appStart = startSpan("app_start.cold", { "app_start.type": "cold" }, null, 1, t0, "app_start");
  const t = boot === undefined ? await bootstrap() : boot;
  if (!t?.enabled) {
    on = false;
    buf = [];
    shutdown();
    return;
  }
  settings = t;
  sampled = Number.parseInt(session.replace(/-/g, "").slice(-8), 16) / 2 ** 32 < (t.sample ?? 1);
  origins = [originOf(o.host), ...(t.propagate_origins ?? []).filter((x) => x !== "self")].map(
    originRe,
  );
  appStart?.end();
  appStart = undefined;
  await sendStored();
  await flush();
}

/** Removes the instrumentation; recorded spans are dropped. */
export function shutdown(): void {
  for (const u of undo.splice(0)) u();
  clearTimeout(timer);
  timer = undefined;
  buf = [];
  o = null;
  settings = null;
  on = false;
  active = undefined;
  appStart = undefined;
  rawFetch = (...a) => g.fetch(...a);
}

export const KetTracing = { init, startSpan, withSpan, flush, navigationIntegration, shutdown };
