import { type Decoded, decodeFrame } from "@ket/wire/decode";
import { vi } from "vitest";
import { decompress } from "../../wire/scripts/decompress.ts";
import { init, type Ket, type KetOptions } from "../src/index.ts";

export interface Req {
  method: string;
  path: string;
  headers: Record<string, string>;
  /** A copy: the SDK patches frames in place on retry. */
  body: Uint8Array | string | null;
  keepalive: boolean;
  url: string;
}

export type Reply =
  | { status?: number; body?: unknown; headers?: Record<string, string> }
  | "network";
/** A `Response` is returned as is (e.g. an event stream). */
export type Handler = (r: Req, n: number) => Reply | Response | undefined;

const JSONH = { "content-type": "application/json" };

/** A mock edge: records every request and answers from `handler`, else with a 200. */
export function mockEdge(handler: Handler = () => undefined) {
  const reqs: Req[] = [];
  const counts = new Map<string, number>();
  const fetchMock = vi.fn(async (url: string | URL, init?: RequestInit) => {
    const u = new URL(String(url));
    const body = init?.body;
    const r: Req = {
      method: init?.method ?? "GET",
      path: u.pathname,
      url: String(url),
      headers: Object.fromEntries(
        Object.entries((init?.headers ?? {}) as Record<string, string>).map(([k, v]) => [
          k.toLowerCase(),
          v,
        ]),
      ),
      body: body instanceof Uint8Array ? new Uint8Array(body) : ((body as string) ?? null),
      keepalive: !!init?.keepalive,
    };
    reqs.push(r);
    const n = (counts.get(r.path) ?? 0) + 1;
    counts.set(r.path, n);
    const out = handler(r, n);
    if (out === "network") throw new TypeError("network down");
    if (out instanceof Response) return out;
    if (out)
      return new Response(JSON.stringify(out.body ?? {}), {
        status: out.status ?? 200,
        headers: { ...JSONH, ...out.headers },
      });
    if (r.path === "/i/v1/capabilities")
      return new Response(
        JSON.stringify({ kpk_versions: [1], codecs: ["none", "deflate-raw", "gzip", "zstd"] }),
        { headers: JSONH },
      );
    // auto consent resolves from the bootstrap: an opt_out region unless a test answers otherwise
    if (r.path === "/f/v1/bootstrap")
      return new Response(
        JSON.stringify({ consent_region: "US-CA", consent_mode: "opt_out", gpc: false }),
        { headers: JSONH },
      );
    if (r.path === "/f/v1/evaluate")
      return new Response(JSON.stringify({ version: 1, flags: {} }), { headers: JSONH });
    return new Response(JSON.stringify({ accepted: 1, duplicate: false }), { headers: JSONH });
  });
  vi.stubGlobal("fetch", fetchMock);
  return {
    reqs,
    batches: () => reqs.filter((r) => r.path === "/i/v1/batch"),
    /** `$consent` proof records sent while analytics was not granted (`/i/v1/e`). */
    proofs: () =>
      reqs.filter((r) => r.path === "/i/v1/e").map((r) => JSON.parse(r.body as string)),
    kpk: () =>
      reqs
        .filter((r) => r.path === "/i/v1/batch")
        .map((r) => decodeFrame(r.body as Uint8Array, decompress)),
    flagReqs: () => reqs.filter((r) => r.path === "/f/v1/evaluate"),
    streamReqs: () => reqs.filter((r) => r.path === "/f/v1/stream"),
  };
}

export const frameOf = (r: Req): Decoded => decodeFrame(r.body as Uint8Array, decompress);

const made: Ket[] = [];
let n = 0;
export const newKey = () => `ket_pk_test${++n}` as const;

/** `init` with a unique key unless one is given, autocapture off unless asked; shut down by `closeAll`. */
export function mk(o: Partial<KetOptions> = {}, key: `ket_pk_${string}` = newKey()): Ket {
  const k = init(key, {
    host: "https://ket.test",
    flushIntervalMs: 3_600_000,
    autocapture: false,
    crashes: false,
    ...o,
  });
  made.push(k);
  return k;
}

export async function closeAll() {
  for (const k of made.splice(0)) await k.shutdown().catch(() => {});
}

/** Lets promise chains and mock fetches settle. */
export const settle = async (times = 20) => {
  for (let i = 0; i < times; i++) await Promise.resolve();
  await new Promise((r) => setTimeout(r, 0));
};

/** A Web Locks stub: one holder per name, `ifAvailable` answers null when it is taken. */
export function stubLocks() {
  const held = new Set<string>();
  const locks = {
    held,
    /** Another tab holds the lock. */
    deny: false,
    async request(
      name: string,
      opts: { ifAvailable?: boolean },
      cb: (l: object | null) => Promise<void>,
    ) {
      if (locks.deny || held.has(name)) return opts.ifAvailable ? cb(null) : undefined;
      held.add(name);
      try {
        return await cb({ name });
      } finally {
        held.delete(name);
      }
    },
  };
  Object.defineProperty(navigator, "locks", { value: locks, configurable: true });
  return locks;
}

export const unstubLocks = () => {
  delete (navigator as { locks?: unknown }).locks;
  delete (navigator as { onLine?: unknown }).onLine;
};

export const setOnline = (v: boolean) =>
  Object.defineProperty(navigator, "onLine", { value: v, configurable: true });

/** Fake clock and timeouts only: fake-indexeddb schedules with setImmediate, which must stay real. */
export const fake = () => vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "Date"] });

/** Lets IndexedDB-backed work finish (fake-indexeddb runs on real setImmediate). */
export const tick = async (n = 15) => {
  for (let i = 0; i < n; i++) await new Promise((r) => setImmediate(r));
};

/** Advances the fake clock, then lets IndexedDB-backed work triggered by timers finish. */
export const adv = async (ms: number) => {
  await vi.advanceTimersByTimeAsync(ms);
  await tick(40);
};

const enc = new TextEncoder();

/** A fake `text/event-stream` response the test writes events into. */
export function sse() {
  let ctl!: ReadableStreamDefaultController<Uint8Array>;
  const s = {
    cancelled: false,
    res: new Response(
      new ReadableStream<Uint8Array>({
        start: (c) => {
          ctl = c;
        },
        cancel: () => {
          s.cancelled = true;
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    ),
    /** One event; `split` sends it in two chunks to exercise the line buffer. */
    send(event: string, data: unknown, split = false) {
      const t = `event: ${event}\r\ndata: ${JSON.stringify(data)}\r\n\r\n`;
      if (split) {
        ctl.enqueue(enc.encode(t.slice(0, 9)));
        ctl.enqueue(enc.encode(t.slice(9)));
      } else ctl.enqueue(enc.encode(t));
    },
    raw: (t: string) => ctl.enqueue(enc.encode(t)),
    end: () => ctl.close(),
  };
  return s;
}
