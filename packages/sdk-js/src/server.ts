// The stateless server client behind `@ket/js/node` and `@ket/js/edge` (02 §14.1, SDK_SPEC.md §4):
// a memory queue (a file optionally, Node), frozen KPK frames, up to 4 requests in flight, the browser
// SDK's response table, request-scoped context, crash capture (06 §2) and local flag evaluation.
import type { KpkEvent, Props } from "@ket/wire";
import { purposeBits, recorded } from "./consent.ts";
import { buildFrame, jsonBody, stamp, withUuids, type Zip } from "./frame.ts";
import { type Counters, sanitize } from "./limits.ts";
import { type AnyRequest, header, type RequestMetaOptions, requestMeta } from "./request.ts";
import { annotationsClient, type KetAnnotations } from "./server-annotations.ts";
import {
  type CaptureExceptionOptions,
  type CrashDeps,
  type CrashOptions,
  createCrashes,
} from "./server-crash.ts";
import { createServerFlags, type KetServerFlags, type ServerFlagsOptions } from "./server-flags.ts";
import type { Frame } from "./store.ts";
import { type IdentitySecret, type MintOptions, mintUserToken } from "./token.ts";
import type { Purpose } from "./types.ts";
import { DAY, sesForm, timeoutSignal, tm, uuidv7 } from "./util.ts";

export type { KpkEvent, Props } from "@ket/wire";
export type { AnyRequest, RequestMeta, RequestMetaOptions } from "./request.ts";
export { crashRequest, requestMeta } from "./request.ts";
export type {
  Annotation,
  AnnotationInput,
  AnnotationQuery,
  KetAnnotations,
} from "./server-annotations.ts";
export type { CaptureExceptionOptions, CrashEvent, CrashOptions } from "./server-crash.ts";
export type {
  FlagKind,
  FlagPayload,
  KetServerFlags,
  RulesCache,
  ServerFlagsOptions,
} from "./server-flags.ts";
export type { IdentitySecret, MintOptions } from "./token.ts";
export type { EvalContext, EvaluationDetails, FlagValue, KetBootstrap } from "./types.ts";

export const LIB_VERSION = "0.1.0";
const KPK = "application/vnd.ket.kpk";
const MAX_BATCH = 1000;
const HOUR = 3_600_000;
const BACKOFF_BASE = 1000;
const BACKOFF_CAP = 300_000;
const MAX_AGE = 7 * DAY;
const RETRYABLE = new Set([404, 405, 408, 421, 429]);
const STATS = ["dropped", "retries", "dropped_values"] as const;
const ACTIVE_MAX = 50;
const SAVE_MS = 250;

export interface ServerOptions {
  /** Required: there is no default Ket host (OD-75). */
  host: string;
  /** Events per batch trigger; default 500 (at most 1000). */
  flushAt?: number;
  /** Batch interval; default 1000 ms. */
  flushIntervalMs?: number;
  /** Events held in memory; past it the oldest are dropped and counted. Default 10,000. */
  maxQueue?: number;
  /** Requests in flight at once, 1 to 4 (SDK_SPEC §4); default 4. */
  maxInFlight?: number;
  /** Per-request timeout; default 10,000 ms. */
  timeoutMs?: number;
  /** The env identity secret, for `users.mintToken`. */
  identitySecret?: IdentitySecret;
  /** Runs last on every event, for redaction; null drops it. */
  beforeSend?: (e: KpkEvent) => KpkEvent | null;
  /** Local flag evaluation (05 §6.3), on by default: rules download and stream at init. `false`: none. */
  flags?: false | ServerFlagsOptions;
  /** Crash capture (06 §2); `false` turns off the Node handlers. `captureException` always works. */
  crashes?: false | CrashOptions;
  /** Crash `release` (e.g. `api@1.4.2`, joins crash releases), `dist` and client slug. */
  release?: string;
  dist?: string;
  client?: string;
  debug?: boolean;
}

/** Who an event is about: at least one of them. `distinctId` is a synonym of `userId`. */
export interface Ids {
  userId?: string;
  distinctId?: string;
  anonymousId?: string;
}

export interface Common extends Ids {
  /** Event time; default now. Server keys carry trusted timestamps. */
  timestamp?: Date | number;
  /** An explicit event uuid: Ket keeps one event per uuid, so a resend is not counted twice. */
  uuid?: string;
  /** A browser session id (canonical uuid) to join, e.g. forwarded by the app. */
  sessionId?: string;
  groups?: Record<string, string>;
  /** The end user's IP when this backend proxies their events (`$ip`; only server keys may set it). */
  ip?: string;
  /** The end user's user agent (`$user_agent`), parsed for OS, browser and device. */
  userAgent?: string;
  /**
   * The user's recorded consent (06 §5.3.3): sent as the event's bitmask, so the edge keeps the
   * granted purposes; without it the edge applies analytics only (no region is known for a backend).
   */
  consent?: Partial<Record<Purpose, boolean>>;
}

export interface CaptureInput extends Common {
  event: string;
  properties?: Props;
  set?: Props;
  setOnce?: Props;
  unset?: string[];
}

/**
 * Defaults for every event, crash and AI header inside `withContext` (`AsyncLocalStorage` on Node and
 * where the runtime has it): typically set once per request by `middleware()`.
 */
export interface RequestScope {
  userId?: string;
  anonymousId?: string;
  sessionId?: string;
  ip?: string;
  userAgent?: string;
  groups?: Record<string, string>;
  /** Merged under each event's own properties. */
  properties?: Props;
  /** Attached to crashes captured in the scope. */
  request?: { method?: string; url?: string };
  /** The request user's recorded consent: the default `consent` of every event in the scope. */
  consent?: Partial<Record<Purpose, boolean>>;
  /** The runtime's `waitUntil` (Workers `ctx.waitUntil`, Next `after`): background sends use it. */
  waitUntil?: (p: Promise<unknown>) => void;
  /**
   * The Cloudflare ray id of the incoming request, sent to Ket as `ket-edge-ray` so the request traces of the
   * calls made here link back to the Worker. `@ket/js/edge` reads it from `cf-ray`.
   */
  edgeRay?: string;
}

/** How a middleware reads who a request is about. */
export interface MiddlewareOptions<Req> extends RequestMetaOptions {
  /** Ids (and other scope fields) of the request's user, e.g. from the session. */
  identify?: (req: Req) => RequestScope | undefined;
}

/** A Hono context: what `hono()` reads. */
export type HonoLike = { req: { raw: Request } };

export interface KetServer {
  capture(e: CaptureInput): void;
  /** The SDK_SPEC name of `capture`. */
  track(e: CaptureInput): void;
  /** `$identify`: links `anonymousId` (if given) to `userId`, with person properties. */
  identify(e: Common & { set?: Props; setOnce?: Props }): void;
  /**
   * `$consent`: records a user's decision (the proof row of `consent_records.list`, 06 §5.3.2), e.g.
   * from your own settings page; pass the same purposes as `consent` on later events.
   */
  setConsent(
    e: Common & {
      purposes: Partial<Record<Purpose, boolean>>;
      policyVersion?: string;
      bannerVersion?: string;
      source?: "banner" | "api" | "settings";
    },
  ): void;
  /** `$set`: person properties without another event. */
  setUserProperties(e: Common & { set?: Props; setOnce?: Props; unset?: string[] }): void;
  /** `$create_alias`: `userId` becomes an alias of `previousId`. */
  alias(e: Common & { userId: string; previousId: string }): void;
  /** `$groupidentify`, attributed to the given ids. */
  group(e: Common & { groupType: string; groupKey: string; properties?: Props }): void;
  /** The PostHog name of `group`. */
  groupIdentify(e: Common & { groupType: string; groupKey: string; properties?: Props }): void;
  /**
   * Sends a `ket.crash` (06 §2.2.2) with the scope's ids and request, `$active_flags` in `extra`.
   * Returns the crash id, or null when it is sampled out, ignored or dropped by `beforeSend`.
   */
  captureException(error: unknown, o?: CaptureExceptionOptions): string | null;
  /** Runs `fn` with `scope` as the defaults of everything captured inside it (nested scopes merge). */
  withContext<T>(scope: RequestScope, fn: () => T): T;
  /** `withContext` with the request's IP, user agent, method and path. */
  withRequest<T>(req: AnyRequest, fn: () => T, scope?: RequestScope & RequestMetaOptions): T;
  /** The current scope, if any. */
  getContext(): RequestScope | undefined;
  /** Express / Connect / Fastify `onRequest` middleware: `(req, res, next)` inside `withRequest`. */
  middleware<Req extends AnyRequest = AnyRequest>(
    o?: MiddlewareOptions<Req>,
  ): (req: Req, res: unknown, next: () => void) => void;
  /** Hono middleware: `(c, next)` inside `withRequest(c.req.raw)`. */
  hono<C extends HonoLike = HonoLike>(
    o?: MiddlewareOptions<C>,
  ): (c: C, next: () => Promise<void>) => Promise<void>;
  /** Express error middleware: captures the error (`mechanism: express`), then passes it on. */
  errorHandler(): (err: unknown, req: unknown, res: unknown, next: (e?: unknown) => void) => void;
  /** Sends what can be sent now; resolves when the queues are empty or waiting out a backoff. */
  flush(): Promise<void>;
  /** Stops accepting events and drains, waiting out backoffs for up to `timeoutMs` (default 30 s). */
  shutdown(timeoutMs?: number): Promise<void>;
  /** Turns debug logging on or off. */
  debug(on?: boolean): void;
  users: { mintToken(appUserId: string, o?: MintOptions): Promise<string> };
  ai: {
    mintUserToken(appUserId: string, o?: MintOptions): Promise<string>;
    /** The `ket-user-id`, `ket-session-id` and `ket-conversation-id` headers of 04 §2.2 (scope ids by default). */
    headers(o?: {
      userId?: string;
      sessionId?: string;
      conversationId?: string;
    }): Record<string, string>;
  };
  /** Local evaluation (05 §6.3, §19); `shutdown()` closes it. */
  flags: KetServerFlags;
  /** Chart annotations of the key's project (22 §20), e.g. a deploy marker from CI. */
  annotations: KetAnnotations;
}

/** A persisted queue (Node `queuePath`): the snapshot is rewritten after changes. */
export interface PersistedQueue {
  events: KpkEvent[];
  frames: { id: string; created: number; events: KpkEvent[]; stats: Frame["stats"] }[];
}
export interface Persist {
  load(): PersistedQueue | null;
  save(q: PersistedQueue): void;
}

/** A per-runtime context store: Node's `AsyncLocalStorage`, or anything with its two methods. */
export interface ScopeStore {
  run<T>(s: RequestScope, fn: () => T): T;
  getStore(): RequestScope | undefined;
}

/** What differs between the Node and edge builds. */
export interface Platform {
  lib: string;
  zip?: Zip;
  persist?: Persist;
  scope?: ScopeStore;
  crash?: Pick<CrashDeps, "platform" | "contexts" | "readSource">;
  /** No fetch, timer or random value at construction (Workers global scope). */
  lazy?: boolean;
}

/** A Cloudflare ray id, with or without the data center: nothing else goes into a header. */
const RAY = /^[0-9a-f]{16}(-[A-Z]{3,4})?$/;

const tsOf = (t: Date | number | undefined) =>
  t == null ? Date.now() : typeof t === "number" ? t : t.getTime();

/** Without `AsyncLocalStorage`: the scope holds for the synchronous part of `fn` only. */
// shortcut: a sync stack loses the scope across awaits; runtimes without AsyncLocalStorage get that
function syncScope(): ScopeStore {
  const stack: RequestScope[] = [];
  return {
    run(s, fn) {
      stack.push(s);
      try {
        return fn();
      } finally {
        stack.pop();
      }
    },
    getStore: () => stack[stack.length - 1],
  };
}

/** Builds a client; `platform` says what the Node and edge builds add. */
export function createServerClient(
  key: `ket_sk_${string}`,
  o: ServerOptions,
  platform: Platform,
): KetServer {
  if (typeof key !== "string" || !key.startsWith("ket_sk_"))
    throw new TypeError("a ket_sk_ server key is required");
  if (!o?.host) throw new TypeError("host is required");
  const host = o.host.replace(/\/+$/, "");
  const flushAt = Math.min(Math.max(o.flushAt ?? 500, 1), MAX_BATCH);
  const flushMs = o.flushIntervalMs ?? 1000;
  const maxQueue = o.maxQueue ?? 10_000;
  const maxInFlight = Math.min(Math.max(Math.floor(o.maxInFlight ?? 4), 1), 4);
  const timeoutMs = o.timeoutMs ?? 10_000;
  const context = { $lib: platform.lib, $lib_version: LIB_VERSION };
  const scopes = platform.scope ?? syncScope();
  const rayHeader = (): Record<string, string> => {
    const ray = scopes.getStore()?.edgeRay;
    return ray && RAY.test(ray) ? { "ket-edge-ray": ray } : {};
  };
  const persist = platform.persist;
  let dbg = !!o.debug;
  const log = (...a: unknown[]) => {
    if (dbg) console.log("[ket]", ...a);
  };

  const counters: Counters = { dropped: 0, retries: 0, dropped_values: 0 };
  let queue: KpkEvent[] = [];
  /** Frozen frames, oldest first; up to `maxInFlight` of them in flight. */
  const frames: Frame[] = [];
  const busy = new Set<Frame>();
  /** Batch ids already posted once: a resend sets the RETRY flag. */
  const sent = new Set<string>();
  let attempts = 0;
  let nextAt = 0;
  let pausedUntil = 0;
  let json = false;
  let zipOk = true;
  /** When the client last fell back (JSON or codec 0) or asked for capabilities. */
  let capsAt = 0;
  let closed = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let workers = 0;
  let idle: Promise<void> | null = null;
  let toIdle: (() => void) | undefined;
  let freezing: Promise<void> | null = null;
  let restoring: Promise<void> | null = null;

  // --- the file queue (Node `queuePath`) ---
  let saveT: ReturnType<typeof setTimeout> | undefined;
  const snapshot = (): PersistedQueue => ({
    events: queue,
    frames: frames.map((f) => ({
      id: f.id,
      created: f.created,
      events: withUuids(f.events, f.id),
      stats: f.stats,
    })),
  });
  const saveNow = () => {
    clearTimeout(saveT);
    saveT = undefined;
    persist?.save(snapshot());
  };
  // shortcut: rewrites the whole snapshot (≤ maxQueue events) at most every 250 ms; an append log if that is too slow
  const dirty = () => {
    if (persist && !saveT) saveT = tm(saveNow, SAVE_MS);
  };

  const arm = (ms: number) => {
    if (timer || closed) return;
    timer = tm(
      () => {
        timer = undefined;
        void drain();
      },
      Math.max(ms, 0),
    );
  };

  // --- flags read, for `$active_flags` on crashes (05 §7.1): per scope, else per process ---
  const activeByScope = new WeakMap<RequestScope, Map<string, string>>();
  const activeAll = new Map<string, string>();
  const noteRead = (k: string, variant: string | undefined) => {
    const s = scopes.getStore();
    let m = activeAll;
    if (s) {
      m = activeByScope.get(s) ?? new Map();
      activeByScope.set(s, m);
    }
    m.delete(k);
    m.set(k, variant ?? "");
    if (m.size > ACTIVE_MAX) m.delete(m.keys().next().value as string);
  };
  const activeFlags = () => {
    const s = scopes.getStore();
    return Object.fromEntries((s && activeByScope.get(s)) || activeAll);
  };

  /** `scoped`: the caller's event, with the scope's defaults; internal events (flags) take none. */
  const capture = (
    name: string,
    c0: Common,
    props?: Props,
    extra: Partial<KpkEvent> = {},
    scoped = false,
  ) => {
    if (closed) return log("event after shutdown dropped");
    const s = scoped ? scopes.getStore() : undefined;
    // An event for another user than the scope's takes none of the scope's browser ids (no false merge).
    const own = (c0.userId ?? c0.distinctId ?? s?.userId) === s?.userId;
    const c: Common = s
      ? {
          ...c0,
          userId: c0.userId ?? c0.distinctId ?? s.userId,
          anonymousId: c0.anonymousId ?? (own ? s.anonymousId : undefined),
          sessionId: c0.sessionId ?? (own ? s.sessionId : undefined),
          ip: c0.ip ?? s.ip,
          userAgent: c0.userAgent ?? s.userAgent,
          groups: s.groups || c0.groups ? { ...s.groups, ...c0.groups } : undefined,
        }
      : c0;
    const uuid = c.uuid ?? (persist ? uuidv7() : undefined); // a file queue may re-batch: explicit uuids
    const ev: KpkEvent = {
      event: name,
      ts: tsOf(c.timestamp),
      ...(uuid ? { uuid } : {}),
      anonymous_id: c.anonymousId ?? null,
      app_user_id: c.userId ?? c.distinctId ?? null,
      session_id: c.sessionId ?? null,
      context:
        c.ip || c.userAgent
          ? {
              ...context,
              ...(c.ip ? { $ip: c.ip } : {}),
              ...(c.userAgent ? { $user_agent: c.userAgent } : {}),
            }
          : context,
      properties: { ...s?.properties, ...props },
      ...(c.groups ? { groups: { ...c.groups } } : {}),
      ...(c0.consent || s?.consent ? { consent: purposeBits(c0.consent ?? s?.consent ?? {}) } : {}),
      ...extra,
    };
    let out = sanitize(ev, counters, log);
    if (out && o.beforeSend) {
      try {
        out = o.beforeSend(out);
      } catch (e) {
        log("beforeSend threw; event kept", e);
      }
      if (!out) return log("event dropped by beforeSend");
      out = sanitize(out, counters, log);
    }
    if (!out) {
      counters.dropped++;
      return;
    }
    queue.push(out);
    if (queue.length > maxQueue) {
      queue.shift();
      counters.dropped++;
      log("queue full: oldest event dropped");
    }
    dirty();
    if (queue.length >= flushAt) void drain();
    else arm(flushMs);
  };

  const reset = () => {
    attempts = 0;
    nextAt = 0;
  };
  const remove = (f: Frame) => {
    const i = frames.indexOf(f);
    if (i >= 0) frames.splice(i, 1);
    sent.delete(f.id);
    dirty();
  };
  /** Drops a frame; its events count as dropped and its stats delta goes back. */
  const drop = (f: Frame, why: string) => {
    remove(f);
    log(`batch ${f.id} dropped: ${why}`);
    counters.dropped += f.events.length;
    for (const k of STATS) counters[k] += f.stats?.[k] ?? 0;
    reset();
  };

  const build = (evs: KpkEvent[], id: string, stats: Frame["stats"], deflate = zipOk && !json) =>
    buildFrame(evs, { id, identity: [], stats, now: Date.now(), deflate, zip: platform.zip });

  /** Moves up to 1000 queued events into a frozen frame (fewer when a limit says split). */
  const freeze = async () => {
    // Out of the queue while encoding, so an overflow drop cannot remove them too.
    const evs0 = queue.splice(0, MAX_BATCH);
    const id = uuidv7();
    for (let n = evs0.length; ; n = Math.ceil(n / 2)) {
      const evs = evs0.slice(0, n);
      const snap = { ...counters };
      const stats: Record<string, number> = {};
      for (const k of STATS) if (snap[k]) stats[k] = snap[k];
      const attach = Object.keys(stats).length > 0;
      if (attach) {
        stats.queue_len = queue.length + evs0.length;
        stats.oldest_ms = Math.max(0, Date.now() - Math.min(...evs.map((e) => e.ts)));
      }
      const r = await build(evs, id, attach ? stats : null);
      if (r === "big" && n > 1) continue;
      queue = [...evs0.slice(n), ...queue];
      if (r === "big") {
        log("event dropped: no frame can hold it");
        counters.dropped++;
        return;
      }
      for (const k of STATS) counters[k] -= snap[k];
      counters.dropped_values += r.droppedValues;
      frames.push(r.frame);
      dirty();
      return;
    }
  };
  /** One freeze at a time: the counters' delta is taken once. */
  const freezeOnce = () => {
    freezing ??= freeze().finally(() => {
      freezing = null;
    });
    return freezing;
  };

  /** Restores the file queue: frames are rebuilt from their events, with the same batch ids. */
  if (persist) {
    const saved = persist.load();
    if (saved) {
      queue = Array.isArray(saved.events) ? saved.events : [];
      restoring = (async () => {
        for (const f of saved.frames ?? []) {
          const r = await build(f.events, f.id, f.stats);
          if (r === "big") counters.dropped += f.events.length;
          else frames.push({ ...r.frame, created: f.created });
        }
      })()
        .catch((e) => log("queue file restore failed", e))
        .finally(() => {
          restoring = null;
        });
      log(`restored ${queue.length} events and ${saved.frames?.length ?? 0} batches`);
    }
  }

  const retryAfterMs = (res: Response): number => {
    const v = res.headers.get("retry-after");
    if (!v) return 0;
    const sec = Number(v);
    const ms = Number.isFinite(sec) ? sec * 1000 : Date.parse(v) - Date.now();
    return Number.isFinite(ms) ? Math.max(0, ms) : 0;
  };

  /** While degraded (JSON or codec 0), asks `/i/v1/capabilities` once a day whether KPK / compression is back. */
  const capsDue = () => (json || !zipOk) && Date.now() - capsAt >= DAY;
  const caps = async () => {
    capsAt = Date.now();
    try {
      const res = await fetch(`${host}/i/v1/capabilities`, { signal: timeoutSignal(timeoutMs) });
      if (!res.ok) {
        await res.body?.cancel().catch(() => {});
        return;
      }
      const j = (await res.json()) as { kpk_versions?: unknown; codecs?: unknown };
      if (Array.isArray(j.kpk_versions) && j.kpk_versions.includes(1)) json = false;
      if (Array.isArray(j.codecs) && j.codecs.some((c) => c === "zstd" || c === "deflate-raw"))
        zipOk = true;
      log(`capabilities: ${json ? "json" : "kpk"}, compression ${zipOk ? "on" : "off"}`);
    } catch (e) {
      log("capabilities failed", e);
    }
  };

  const post = async (f: Frame): Promise<Response | null> => {
    const now = Date.now();
    let body: Uint8Array | string;
    if (json) body = jsonBody(f, now);
    else {
      stamp(f.bytes, now, sent.has(f.id));
      body = f.bytes;
    }
    sent.add(f.id);
    try {
      return await fetch(`${host}/i/v1/batch`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${key}`,
          "content-type": json ? "application/json" : KPK,
          // the invocation that flushes: a batch may also hold events of other requests
          ...rayHeader(),
        },
        body: body as BodyInit,
        // A black-holed request must not block the queue; an abort is a network error.
        signal: timeoutSignal(timeoutMs),
      });
    } catch (e) {
      log("send failed", e);
      return null;
    }
  };

  /** Handles one response for `f`; false stops this worker (paused). */
  const handle = async (f: Frame, res: Response | null): Promise<boolean> => {
    const status = res ? res.status : 0;
    if (res?.ok) {
      await res.body?.cancel().catch(() => {});
      remove(f);
      reset();
      return true;
    }
    if (status === 413) {
      if (f.events.length < 2) {
        drop(f, "a single event is over the size limit");
        return true;
      }
      // New batch ids with the original derived uuids made explicit, so dedup holds (SDK_SPEC §4).
      const evs = withUuids(f.events, f.id);
      const mid = Math.ceil(evs.length / 2);
      const halves = await Promise.all(
        [evs.slice(0, mid), evs.slice(mid)].map((part, i) =>
          build(part, uuidv7(), i === 0 ? f.stats : null),
        ),
      );
      if (halves.some((x) => x === "big")) {
        drop(f, "cannot be split further");
        return true;
      }
      const [a, b] = halves.map((x, i) => ({
        ...(x as { frame: Frame }).frame,
        created: f.created + i,
      }));
      frames.splice(frames.indexOf(f), 1, a, b);
      sent.delete(f.id);
      dirty();
      reset();
      return true;
    }
    if (status === 415) {
      zipOk = false;
      capsAt = Date.now();
      if (f.codec === 0 || json) {
        drop(f, "unsupported codec");
        return true;
      }
      const r = await build(withUuids(f.events, f.id), f.id, f.stats, false);
      if (r === "big") drop(f, "cannot re-encode");
      else frames[frames.indexOf(f)] = { ...r.frame, created: f.created };
      return true;
    }
    if (
      status === 400 &&
      !json &&
      (await res?.text().catch(() => ""))?.includes("unsupported_wire_version")
    ) {
      // until the next capabilities check (a day); this batch is resent as JSON
      json = true;
      capsAt = Date.now();
      return true;
    }
    if (status === 401 || status === 403) {
      pausedUntil = Date.now() + HOUR;
      log(`ingest answered ${status}: sending paused for 1 h`);
      return false;
    }
    if (status === 0 || status >= 500 || RETRYABLE.has(status)) {
      const jitter = Math.random() * Math.min(BACKOFF_CAP, BACKOFF_BASE * 2 ** attempts);
      attempts++;
      counters.retries++;
      nextAt = Math.max(nextAt, Date.now() + Math.max(jitter, res ? retryAfterMs(res) : 0));
      return true;
    }
    drop(f, `rejected with ${status}`);
    return true;
  };

  /** One worker: sends free frames, oldest first, freezing more from the queue. */
  const pass = async () => {
    if (restoring) await restoring;
    for (;;) {
      const now = Date.now();
      if (now < pausedUntil || now < nextAt) return;
      if (capsDue()) await caps();
      const f = frames.find((x) => !busy.has(x));
      if (!f) {
        if (freezing) await freezing;
        else if (!queue.length) return;
        else await freezeOnce();
        continue;
      }
      if (now - f.created > MAX_AGE) {
        drop(f, "older than 7 days");
        continue;
      }
      busy.add(f);
      try {
        if (!(await handle(f, await post(f)))) return;
      } finally {
        busy.delete(f);
      }
    }
  };

  const blockedFor = () => Math.max(nextAt, pausedUntil) - Date.now();
  const pending = () => queue.length + frames.length > 0;

  const drain = (): Promise<void> => {
    while (workers < maxInFlight) {
      workers++;
      void pass()
        .catch((e) => log("send loop failed", e))
        .finally(() => {
          if (--workers) return;
          const done = toIdle;
          idle = null;
          toIdle = undefined;
          if (pending()) arm(Math.max(blockedFor(), flushMs));
          done?.();
        });
    }
    idle ??= new Promise<void>((r) => {
      toIdle = r;
    });
    return idle;
  };

  const mint = (appUserId: string, m?: MintOptions) =>
    o.identitySecret
      ? mintUserToken(o.identitySecret, appUserId, m)
      : Promise.reject(new Error("identitySecret is not configured"));

  const flags = createServerFlags(o.flags, {
    host,
    key,
    timeoutMs,
    capture,
    log,
    onRead: noteRead,
    waitUntil: () => scopes.getStore()?.waitUntil,
    headers: rayHeader,
    lazy: platform.lazy,
  });

  const crashes = createCrashes(o.crashes, {
    host,
    key,
    timeoutMs,
    lib: platform.lib,
    version: LIB_VERSION,
    platform: platform.crash?.platform ?? "javascript",
    contexts: platform.crash?.contexts,
    readSource: platform.crash?.readSource,
    release: o.release,
    dist: o.dist,
    client: o.client,
    headers: rayHeader,
    log,
  });

  const person = (e: { set?: Props; setOnce?: Props; unset?: string[] }): Partial<KpkEvent> => ({
    ...(e.set ? { set: e.set } : {}),
    ...(e.setOnce ? { set_once: e.setOnce } : {}),
    ...(e.unset ? { unset: e.unset } : {}),
  });

  const flushAll = () => Promise.all([drain(), crashes.flush()]).then(() => {});

  const withContext = <T>(scope: RequestScope, fn: () => T): T => {
    const outer = scopes.getStore();
    return scopes.run(outer ? { ...outer, ...scope } : { ...scope }, fn);
  };
  const withRequest = <T>(
    req: AnyRequest,
    fn: () => T,
    scope: RequestScope & RequestMetaOptions = {},
  ): T => {
    const { trustProxy, ...rest } = scope;
    const m = requestMeta(req, { trustProxy });
    const ray = platform.lib === "ket-edge" ? header(req, "cf-ray") : undefined;
    return withContext({ ...m, ...(ray ? { edgeRay: ray } : {}), ...rest }, fn);
  };

  const captureException = (err: unknown, c: CaptureExceptionOptions = {}) => {
    const s = scopes.getStore();
    return crashes.capture(
      err,
      {
        ...c,
        userId: c.userId ?? s?.userId,
        anonymousId: c.anonymousId ?? s?.anonymousId,
        sessionId: c.sessionId ?? s?.sessionId,
        request:
          c.request ??
          (s?.request || s?.userAgent
            ? {
                ...s?.request,
                ...(s?.userAgent ? { headers: { "user-agent": s.userAgent } } : {}),
              }
            : undefined),
      },
      { $active_flags: activeFlags() },
    );
  };

  const group = (e: Common & { groupType: string; groupKey: string; properties?: Props }) =>
    capture(
      "$groupidentify",
      e,
      { $group_type: e.groupType, $group_key: e.groupKey },
      e.properties ? { set: e.properties } : {},
      true,
    );
  const track = (e: CaptureInput) => capture(e.event, e, e.properties, person(e), true);

  return {
    capture: track,
    track,
    identify: (e) => capture("$identify", e, {}, person(e), true),
    setUserProperties: (e) => capture("$set", e, {}, person(e), true),
    setConsent: (e) =>
      capture(
        "$consent",
        { ...e, consent: e.purposes },
        {
          purposes: recorded(e.purposes),
          ...(e.policyVersion ? { policy_version: e.policyVersion } : {}),
          ...(e.bannerVersion ? { banner_version: e.bannerVersion } : {}),
          source: e.source ?? "api",
        },
        {},
        true,
      ),
    alias: (e) => capture("$create_alias", e, { $previous_id: e.previousId }, {}, true),
    group,
    groupIdentify: group,
    captureException,
    withContext,
    withRequest,
    getContext: () => scopes.getStore(),
    middleware:
      (m = {}) =>
      (req, _res, next) =>
        withRequest(req, next, { trustProxy: m.trustProxy, ...m.identify?.(req) }),
    hono:
      (m = {}) =>
      (c, next) =>
        withRequest(c.req.raw, next, { trustProxy: m.trustProxy, ...m.identify?.(c) }),
    errorHandler: () => (err, _req, _res, next) => {
      captureException(err, { handled: false, mechanism: "express" });
      next(err);
    },
    flush: flushAll,
    async shutdown(ms = 30_000) {
      await flags.close(); // queues the last eval summary
      closed = true;
      clearTimeout(timer);
      timer = undefined;
      const deadline = Date.now() + ms;
      for (;;) {
        await flushAll();
        const left = crashes.pending() || pending();
        const wait = Math.min(
          Math.max(pending() ? blockedFor() : 0, crashes.pending() ? crashes.blockedFor() : 0),
          deadline - Date.now(),
        );
        if (!left || wait <= 0 || Date.now() < pausedUntil) break;
        await new Promise((r) => setTimeout(r, wait));
      }
      if (persist) saveNow(); // what is left is sent by the next process
      const lost = queue.length + frames.reduce((n, f) => n + f.events.length, 0);
      if (lost)
        log(`shutdown: ${lost} events not delivered${persist ? " (kept in the queue file)" : ""}`);
    },
    debug(on = true) {
      dbg = on;
    },
    users: { mintToken: mint },
    ai: {
      mintUserToken: mint,
      headers(h = {}) {
        const s = scopes.getStore();
        const uid = h.userId ?? s?.userId;
        const ses = h.sessionId ?? s?.sessionId;
        return {
          ...(uid ? { "ket-user-id": uid } : {}),
          // the browser sends the `ses_` form; a canonical uuid is converted to it
          ...(ses ? { "ket-session-id": /^[0-9a-f-]{36}$/i.test(ses) ? sesForm(ses) : ses } : {}),
          ...(h.conversationId ? { "ket-conversation-id": h.conversationId } : {}),
          ...rayHeader(),
        };
      },
    },
    flags,
    annotations: annotationsClient(host, key, timeoutMs),
  };
}
