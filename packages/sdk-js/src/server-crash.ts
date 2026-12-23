// Crash capture for the server clients (06 §2.1–§2.2): errors become `ket.crash` items in a Sentry-style
// envelope, POSTed to `/i/v1/envelope` with the server key. Web APIs only; the Node build adds the
// process handlers and source context (node.ts); the browser crash chunk is crash.ts.
//
// Delivery: a memory queue of 30 envelopes (FIFO drop, 06 §2.1), one request in flight, the event
// queue's backoff (1 s → 5 min, Retry-After) for 408/429/5xx/network, 1 h pause on 401/403, a drop
// for any other status. Dropped envelopes are reported in a `client_report` item of the next one.
import { byteLen, timeoutSignal, tm, uuidv7 } from "./util.ts";

/** One stack frame, oldest call first in a stack (06 §2.2.2). */
export interface CrashFrame {
  function?: string;
  abs_path?: string;
  filename?: string;
  lineno?: number;
  colno?: number;
  in_app?: boolean;
  pre_context?: string[];
  context_line?: string;
  post_context?: string[];
}

export interface CrashException {
  type: string;
  value: string;
  mechanism?: { type: string; handled: boolean };
  stacktrace?: { frames: CrashFrame[] };
}

/** The `ket.crash` item JSON (06 §2.2.2); what `crashes.beforeSend` sees. */
export interface CrashEvent {
  event_id: string;
  timestamp: number;
  platform: string;
  level: "debug" | "info" | "warning" | "error" | "fatal";
  handled: boolean;
  release?: string;
  dist?: string;
  client?: string;
  fingerprint?: string[];
  exception: CrashException[];
  message?: string | null;
  contexts?: Record<string, Record<string, unknown>>;
  tags?: Record<string, string>;
  extra?: Record<string, unknown>;
  request?: { method?: string; url?: string; headers?: Record<string, string> };
  user?: { app_user_id?: string; anonymous_id?: string };
  session_id?: string;
}

export interface CrashOptions {
  /** Node: capture uncaught exceptions (and, in Node's default mode, unhandled rejections). Default true. */
  uncaught?: boolean;
  /**
   * Node: after an uncaught exception, print it and exit with code 1 once the crash is sent (at most
   * 2 s), as Node would, unless another `uncaughtException` listener exists. Default true.
   */
  exit?: boolean;
  /**
   * Node: `"exit"` (default) leaves unhandled rejections to Node (its default mode turns them into
   * uncaught exceptions, captured above); `"capture"` adds an `unhandledRejection` listener that
   * captures them and keeps the process running, like `--unhandled-rejections=warn`.
   */
  unhandledRejections?: "exit" | "capture";
  /** Node: 5 lines of source around in-app frames, read from disk. Off by default (it ships code). */
  sourceContext?: boolean;
  /** Share of crashes sent, 0 to 1; default 1. */
  sampleRate?: number;
  /** A crash whose message (or `type: message`) matches is not sent. */
  ignoreErrors?: (string | RegExp)[];
  /** Runs last, for redaction; null drops the crash. */
  beforeSend?: (e: CrashEvent) => CrashEvent | null;
}

export interface CaptureExceptionOptions {
  userId?: string;
  anonymousId?: string;
  sessionId?: string;
  /** Default true for `captureException`; the uncaught handlers send false. */
  handled?: boolean;
  level?: CrashEvent["level"];
  /** The mechanism type (`generic` by default; `onuncaughtexception`, `express`, …). */
  mechanism?: string;
  tags?: Record<string, string>;
  extra?: Record<string, unknown>;
  fingerprint?: string[];
  request?: CrashEvent["request"];
}

export interface CrashDeps {
  host: string;
  key: string;
  timeoutMs: number;
  lib: string;
  version: string;
  platform: string;
  release?: string;
  dist?: string;
  client?: string;
  contexts?: CrashEvent["contexts"];
  /** Node: source lines of a file (1-based array index 0 = line 1), or null. */
  readSource?: (absPath: string) => string[] | null;
  /** Headers of the current request scope (`ket-edge-ray`). */
  headers?: () => Record<string, string>;
  log(...a: unknown[]): void;
}

const MAX_QUEUE = 30;
const MAX_CAUSES = 10;
const CONTEXT_LINES = 5;
const BACKOFF_BASE = 1000;
const BACKOFF_CAP = 300_000;
const HOUR = 3_600_000;
const RETRYABLE = new Set([404, 405, 408, 421, 429]);
const MAX_LINE = 200;

const LOC = /^(.*?):(\d+)(?::(\d+))?$/;

/** One V8 (`at fn (file:1:2)`) or JSC/Gecko (`fn@file:1:2`) stack line, or null. */
function frameOf(line: string): CrashFrame | null {
  const l = line.trim();
  let fn: string | undefined;
  let loc: string;
  if (l.startsWith("at ")) {
    const s = l.slice(3);
    const i = s.lastIndexOf(" (");
    if (i >= 0 && s.endsWith(")")) {
      fn = s.slice(0, i);
      loc = s.slice(i + 2, -1);
    } else loc = s;
  } else {
    const i = l.indexOf("@");
    if (i < 0) return null;
    fn = l.slice(0, i) || undefined;
    loc = l.slice(i + 1);
    // `fn@file:1:2` needs line and column (as the browser's GECKO), so message text with an `@` is no frame
    if (!/:\d+:\d+$/.test(loc)) return null;
  }
  fn = fn?.replace(/^async /, "");
  const m = LOC.exec(loc);
  const f: CrashFrame = { abs_path: m ? m[1] : loc, ...(fn ? { function: fn } : {}) };
  if (m) {
    f.lineno = Number(m[2]);
    if (m[3]) f.colno = Number(m[3]);
  }
  const p = f.abs_path as string;
  f.filename = p.replace(/^file:\/\//, "");
  f.in_app = !/node_modules|^node:|^internal[/:]|^native$|^<anonymous>$/.test(p);
  return f;
}

/** The frames of `stack`, oldest call first (Sentry order). */
export function parseStack(stack: string | undefined): CrashFrame[] {
  if (!stack) return [];
  const out: CrashFrame[] = [];
  for (const line of stack.split("\n")) {
    const t = line.trim();
    if (!t.startsWith("at ") && !t.includes("@")) continue;
    const f = frameOf(t);
    if (f) out.push(f);
  }
  return out.reverse();
}

const str = (v: unknown): string => {
  if (typeof v === "string") return v;
  try {
    return JSON.stringify(v) ?? String(v);
  } catch {
    return String(v);
  }
};

/** `err` and its `cause` chain as exceptions, innermost (cause) first. */
export function exceptionsOf(err: unknown, mechanism: { type: string; handled: boolean }) {
  const chain: unknown[] = [];
  for (let e = err; e != null && chain.length < MAX_CAUSES && !chain.includes(e); ) {
    chain.push(e);
    e = e instanceof Error ? e.cause : undefined;
  }
  return chain
    .map((e, i): CrashException => {
      const isErr = e instanceof Error;
      const frames = isErr ? parseStack(e.stack) : [];
      return {
        type: isErr ? e.name || e.constructor?.name || "Error" : "Error",
        value: isErr ? e.message : str(e),
        // the outermost carries how it was caught; causes are chained
        mechanism: i === 0 ? mechanism : { type: "chained", handled: mechanism.handled },
        ...(frames.length ? { stacktrace: { frames } } : {}),
      };
    })
    .reverse();
}

const addContext = (f: CrashFrame, read: (p: string) => string[] | null) => {
  if (!f.in_app || !f.lineno || !f.abs_path) return;
  const lines = read(f.abs_path);
  const at = f.lineno - 1;
  if (!lines || at >= lines.length) return;
  const cut = (s: string) => (s.length > MAX_LINE ? s.slice(0, MAX_LINE) : s);
  f.context_line = cut(lines[at]);
  f.pre_context = lines.slice(Math.max(0, at - CONTEXT_LINES), at).map(cut);
  f.post_context = lines.slice(at + 1, at + 1 + CONTEXT_LINES).map(cut);
};

/** The envelope bytes (06 §2.2.1): header, then `length`-prefixed items. */
export function envelope(
  header: Record<string, unknown>,
  items: { type: string; payload: unknown }[],
): string {
  let out = `${JSON.stringify(header)}\n`;
  for (const it of items) {
    const p = JSON.stringify(it.payload);
    out += `${JSON.stringify({ type: it.type, length: byteLen(p), content_type: "application/json" })}\n${p}\n`;
  }
  return out;
}

export interface Crashes {
  capture(err: unknown, o: CaptureExceptionOptions, extra?: Record<string, unknown>): string | null;
  /** Sends what can be sent now; resolves when the queue is empty or waiting out a backoff. */
  flush(): Promise<void>;
  pending(): boolean;
  blockedFor(): number;
}

export function createCrashes(o: CrashOptions | false | undefined, d: CrashDeps): Crashes {
  const opts = o || {};
  const q: { id: string; event: CrashEvent }[] = [];
  const lost: Record<string, number> = {};
  let nextAt = 0;
  let pausedUntil = 0;
  let attempts = 0;
  let sending: Promise<void> | null = null;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const discard = (reason: string) => {
    lost[reason] = (lost[reason] ?? 0) + 1;
  };

  const ignored = (e: CrashEvent) => {
    const x = e.exception[e.exception.length - 1];
    const texts = [e.message ?? "", x ? x.value : "", x ? `${x.type}: ${x.value}` : ""];
    return (opts.ignoreErrors ?? []).some((p) =>
      texts.some((t) => (typeof p === "string" ? t.includes(p) : p.test(t))),
    );
  };

  const post = async (body: string): Promise<Response | null> => {
    try {
      return await fetch(`${d.host}/i/v1/envelope`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${d.key}`,
          "content-type": "application/x-ket-envelope",
          ...d.headers?.(),
        },
        body,
        signal: timeoutSignal(d.timeoutMs),
      });
    } catch (e) {
      d.log("crash send failed", e);
      return null;
    }
  };

  const pass = async () => {
    while (q.length) {
      const now = Date.now();
      if (now < nextAt || now < pausedUntil) return;
      const head = q[0];
      const report = Object.keys(lost).length
        ? {
            timestamp: new Date(now).toISOString(),
            discarded_events: Object.entries(lost).map(([reason, quantity]) => ({
              reason,
              category: "error",
              quantity,
            })),
          }
        : null;
      const body = envelope(
        {
          event_id: head.id,
          sent_at: new Date(now).toISOString(),
          sdk: { name: d.lib, version: d.version },
        },
        [
          { type: "ket.crash", payload: head.event },
          ...(report ? [{ type: "client_report", payload: report }] : []),
        ],
      );
      const res = await post(body);
      const status = res ? res.status : 0;
      await res?.body?.cancel().catch(() => {});
      if (
        res?.ok ||
        (status >= 400 &&
          status < 500 &&
          !RETRYABLE.has(status) &&
          status !== 401 &&
          status !== 403)
      ) {
        if (!res?.ok) d.log(`crash rejected with ${status}`);
        q.shift();
        attempts = 0;
        if (report) for (const r of report.discarded_events) lost[r.reason] -= r.quantity;
        for (const k of Object.keys(lost)) if (lost[k] <= 0) delete lost[k];
        continue;
      }
      if (status === 401 || status === 403) {
        pausedUntil = Date.now() + HOUR;
        d.log(`crash ingest answered ${status}: paused for 1 h`);
        return;
      }
      const ra = Number(res?.headers.get("retry-after"));
      nextAt =
        Date.now() +
        Math.max(
          Math.random() * Math.min(BACKOFF_CAP, BACKOFF_BASE * 2 ** attempts++),
          Number.isFinite(ra) ? ra * 1000 : 0,
        );
      return;
    }
  };

  const blockedFor = () => Math.max(nextAt, pausedUntil) - Date.now();

  const flush = (): Promise<void> => {
    sending ??= pass()
      .catch((e) => d.log("crash send loop failed", e))
      .finally(() => {
        sending = null;
        if (q.length && !timer)
          timer = tm(
            () => {
              timer = undefined;
              void flush();
            },
            Math.max(blockedFor(), 0),
          );
      });
    return sending;
  };

  return {
    capture(err, c, extra) {
      const handled = c.handled ?? true;
      const event: CrashEvent = {
        event_id: uuidv7(),
        timestamp: Date.now(),
        platform: d.platform,
        level: c.level ?? (handled ? "error" : "fatal"),
        handled,
        ...(d.release ? { release: d.release } : {}),
        ...(d.dist ? { dist: d.dist } : {}),
        ...(d.client ? { client: d.client } : {}),
        ...(c.fingerprint ? { fingerprint: c.fingerprint } : {}),
        exception: exceptionsOf(err, { type: c.mechanism ?? "generic", handled }),
        ...(d.contexts ? { contexts: d.contexts } : {}),
        ...(c.tags ? { tags: { ...c.tags } } : {}),
        ...(extra || c.extra ? { extra: { ...extra, ...c.extra } } : {}),
        ...(c.request ? { request: c.request } : {}),
        ...(c.userId || c.anonymousId
          ? {
              user: {
                ...(c.userId ? { app_user_id: c.userId } : {}),
                ...(c.anonymousId ? { anonymous_id: c.anonymousId } : {}),
              },
            }
          : {}),
        ...(c.sessionId ? { session_id: c.sessionId } : {}),
      };
      if (ignored(event)) return null;
      if (Math.random() >= (opts.sampleRate ?? 1)) {
        discard("sample_rate");
        return null;
      }
      const read = opts.sourceContext ? d.readSource : undefined;
      if (read)
        for (const x of event.exception)
          for (const f of x.stacktrace?.frames ?? []) addContext(f, read);
      let out: CrashEvent | null = event;
      if (opts.beforeSend) {
        try {
          out = opts.beforeSend(event);
        } catch (e) {
          d.log("crashes.beforeSend threw; crash kept", e);
        }
      }
      if (!out) {
        discard("before_send");
        return null;
      }
      q.push({ id: out.event_id, event: out });
      if (q.length > MAX_QUEUE) {
        q.splice(sending ? 1 : 0, 1); // q[0] is in flight while sending: drop the oldest unsent one
        discard("queue_overflow");
      }
      void flush();
      return out.event_id;
    },
    flush,
    pending: () => q.length > 0,
    blockedFor,
  };
}
