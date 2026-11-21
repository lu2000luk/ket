// The stateless server client behind `@ket/js/node` and `@ket/js/edge` (02 §14.1, SDK_SPEC.md §4):
// a memory queue, frozen KPK frames, one request in flight, the browser SDK's response table.
import type { KpkEvent, Props } from "@ket/wire";
import { buildFrame, jsonBody, stamp, withUuids, type Zip } from "./frame.ts";
import { type Counters, sanitize } from "./limits.ts";
import type { Frame } from "./store.ts";
import { type IdentitySecret, type MintOptions, mintUserToken } from "./token.ts";
import type { EvalContext, KetBootstrap } from "./types.ts";
import { DAY, hash, isObj, timeoutSignal, tm, uuidv7 } from "./util.ts";

export type { KpkEvent, Props } from "@ket/wire";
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

export interface ServerOptions {
  /** Required: there is no default Ket host (OD-75). */
  host: string;
  /** Events per batch trigger; default 500 (at most 1000). */
  flushAt?: number;
  /** Batch interval; default 1000 ms. */
  flushIntervalMs?: number;
  /** Events held in memory; past it the oldest are dropped and counted. Default 10,000. */
  maxQueue?: number;
  /** Per-request timeout; default 10,000 ms. */
  timeoutMs?: number;
  /** The env identity secret, for `users.mintToken`. */
  identitySecret?: IdentitySecret;
  /** Runs last on every event, for redaction; null drops it. */
  beforeSend?: (e: KpkEvent) => KpkEvent | null;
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
  uuid?: string;
  /** A browser session id (canonical uuid) to join, e.g. forwarded by the app. */
  sessionId?: string;
  groups?: Record<string, string>;
}

export interface CaptureInput extends Common {
  event: string;
  properties?: Props;
  set?: Props;
  setOnce?: Props;
  unset?: string[];
}

export interface KetServer {
  capture(e: CaptureInput): void;
  /** `$identify`: links `anonymousId` (if given) to `userId`, with person properties. */
  identify(e: Common & { set?: Props; setOnce?: Props }): void;
  /** `$create_alias`: `userId` becomes an alias of `previousId`. */
  alias(e: Common & { userId: string; previousId: string }): void;
  /** `$groupidentify`, attributed to the given ids. */
  group(e: Common & { groupType: string; groupKey: string; properties?: Props }): void;
  /** Sends what can be sent now; resolves when the queue is empty or waiting out a backoff. */
  flush(): Promise<void>;
  /** Stops accepting events and drains, waiting out backoffs for up to `timeoutMs` (default 30 s). */
  shutdown(timeoutMs?: number): Promise<void>;
  users: { mintToken(appUserId: string, o?: MintOptions): Promise<string> };
  ai: { mintUserToken(appUserId: string, o?: MintOptions): Promise<string> };
  flags: {
    /**
     * Evaluates for `ctx` and returns the blob for the browser's `bootstrap` option (05 §6.5).
     * Logs no exposure: the browser does, on first read. Rejects when Ket cannot be reached.
     * Only client-visible flags, as a pk would see them, unless `clientOnly: false`.
     */
    bootstrap(
      ctx: EvalContext,
      opts?: { keys?: string[]; clientOnly?: boolean },
    ): Promise<KetBootstrap>;
  };
}

const tsOf = (t: Date | number | undefined) =>
  t == null ? Date.now() : typeof t === "number" ? t : t.getTime();

/** Builds a client; `lib` and `zip` are what differ between the Node and edge builds. */
export function createServerClient(
  key: `ket_sk_${string}`,
  o: ServerOptions,
  platform: { lib: string; zip?: Zip },
): KetServer {
  if (typeof key !== "string" || !key.startsWith("ket_sk_"))
    throw new TypeError("a ket_sk_ server key is required");
  if (!o?.host) throw new TypeError("host is required");
  const host = o.host.replace(/\/+$/, "");
  const flushAt = Math.min(Math.max(o.flushAt ?? 500, 1), MAX_BATCH);
  const flushMs = o.flushIntervalMs ?? 1000;
  const maxQueue = o.maxQueue ?? 10_000;
  const timeoutMs = o.timeoutMs ?? 10_000;
  const context = { $lib: platform.lib, $lib_version: LIB_VERSION };
  const log = (...a: unknown[]) => {
    if (o.debug) console.log("[ket]", ...a);
  };

  const counters: Counters = { dropped: 0, retries: 0, dropped_values: 0 };
  let queue: KpkEvent[] = [];
  /** Frozen frames, oldest first; only the head is ever in flight. */
  const frames: Frame[] = [];
  /** Batch ids already posted once: a resend sets the RETRY flag. */
  const sent = new Set<string>();
  let attempts = 0;
  let nextAt = 0;
  let pausedUntil = 0;
  let json = false;
  let zipOk = true;
  let closed = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let draining: Promise<void> | null = null;
  let again = false;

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

  const capture = (name: string, c: Common, props?: Props, extra: Partial<KpkEvent> = {}) => {
    if (closed) return log("event after shutdown dropped");
    const ev: KpkEvent = {
      event: name,
      ts: tsOf(c.timestamp),
      ...(c.uuid ? { uuid: c.uuid } : {}),
      anonymous_id: c.anonymousId ?? null,
      app_user_id: c.userId ?? c.distinctId ?? null,
      session_id: c.sessionId ?? null,
      context,
      properties: { ...props },
      ...(c.groups ? { groups: { ...c.groups } } : {}),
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
    if (queue.length >= flushAt) void drain();
    else arm(flushMs);
  };

  const reset = () => {
    attempts = 0;
    nextAt = 0;
  };
  /** Drops the head frame; its events count as dropped and its stats delta goes back. */
  const drop = (why: string) => {
    const f = frames.shift() as Frame;
    log(`batch ${f.id} dropped: ${why}`);
    counters.dropped += f.events.length;
    for (const k of STATS) counters[k] += f.stats?.[k] ?? 0;
    sent.delete(f.id);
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
      return;
    }
  };

  const retryAfterMs = (res: Response): number => {
    const v = res.headers.get("retry-after");
    if (!v) return 0;
    const sec = Number(v);
    const ms = Number.isFinite(sec) ? sec * 1000 : Date.parse(v) - Date.now();
    return Number.isFinite(ms) ? Math.max(0, ms) : 0;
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

  const pass = async () => {
    for (;;) {
      const now = Date.now();
      if (now < pausedUntil || now < nextAt) return;
      const f = frames[0];
      if (!f) {
        if (!queue.length) return;
        await freeze();
        continue;
      }
      if (now - f.created > MAX_AGE) {
        drop("older than 7 days");
        continue;
      }
      const res = await post(f);
      const status = res ? res.status : 0;
      if (res?.ok) {
        await res.body?.cancel().catch(() => {});
        frames.shift();
        sent.delete(f.id);
        reset();
        continue;
      }
      if (status === 413) {
        if (f.events.length < 2) {
          drop("a single event is over the size limit");
          continue;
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
          drop("cannot be split further");
          continue;
        }
        const [a, b] = halves.map((x, i) => ({
          ...(x as { frame: Frame }).frame,
          created: f.created + i,
        }));
        frames.splice(0, 1, a, b);
        sent.delete(f.id);
        reset();
        continue;
      }
      if (status === 415) {
        zipOk = false;
        if (f.codec === 0 || json) {
          drop("unsupported codec");
          continue;
        }
        const r = await build(withUuids(f.events, f.id), f.id, f.stats, false);
        if (r === "big") drop("cannot re-encode");
        else frames[0] = { ...r.frame, created: f.created };
        continue;
      }
      if (
        status === 400 &&
        !json &&
        (await res?.text().catch(() => ""))?.includes("unsupported_wire_version")
      ) {
        json = true; // for the life of this client; this batch is resent as JSON
        continue;
      }
      if (status === 401 || status === 403) {
        pausedUntil = Date.now() + HOUR;
        log(`ingest answered ${status}: sending paused for 1 h`);
        return;
      }
      if (status === 0 || status >= 500 || RETRYABLE.has(status)) {
        const jitter = Math.random() * Math.min(BACKOFF_CAP, BACKOFF_BASE * 2 ** attempts);
        attempts++;
        counters.retries++;
        nextAt = Date.now() + Math.max(jitter, res ? retryAfterMs(res) : 0);
        continue;
      }
      drop(`rejected with ${status}`);
    }
  };

  const blockedFor = () => Math.max(nextAt, pausedUntil) - Date.now();
  const pending = () => queue.length + frames.length > 0;

  const drain = (): Promise<void> => {
    if (draining) {
      again = true;
      return draining;
    }
    draining = (async () => {
      do {
        again = false;
        await pass();
      } while (again);
    })()
      .catch((e) => log("send loop failed", e))
      .finally(() => {
        draining = null;
        if (pending()) arm(Math.max(blockedFor(), flushMs));
      });
    return draining;
  };

  const mint = (appUserId: string, m?: MintOptions) =>
    o.identitySecret
      ? mintUserToken(o.identitySecret, appUserId, m)
      : Promise.reject(new Error("identitySecret is not configured"));

  // The seam for local evaluation (#64): the rules payload and flags-core replace this remote call.
  const evaluateRemote = async (ctx: EvalContext, keys?: string[], clientOnly = false) => {
    const res = await fetch(`${host}/f/v1/evaluate`, {
      method: "POST",
      headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
      body: JSON.stringify({
        context: ctx,
        ...(keys ? { keys } : {}),
        exposures: "none",
        ...(clientOnly ? { client_only: true } : {}),
      }),
      signal: timeoutSignal(timeoutMs),
    });
    if (!res.ok) {
      await res.body?.cancel().catch(() => {});
      throw new Error(`flag evaluation answered ${res.status}`);
    }
    const j = (await res.json()) as { version?: unknown; flags?: unknown };
    return {
      version: typeof j.version === "number" ? j.version : 0,
      flags: isObj(j.flags) ? j.flags : {},
    };
  };

  const bootstrap = async (
    ctx: EvalContext,
    opts?: { keys?: string[]; clientOnly?: boolean },
  ): Promise<KetBootstrap> => {
    // the blob goes into page HTML: by default only what a pk may see (05 §6.2 `client_only`)
    const { version, flags } = await evaluateRemote(ctx, opts?.keys, opts?.clientOnly !== false);
    const anon = ctx.user?.anonymousId;
    const uid = ctx.user?.appId;
    const out: KetBootstrap["flags"] = {};
    for (const [k, f] of Object.entries(flags)) {
      if (!isObj(f)) continue;
      const d: Record<string, unknown> = {
        key: k,
        value: f.value ?? null,
        reason: typeof f.reason === "string" ? f.reason : "STATIC",
      };
      for (const [to, from] of [
        ["variant", "variant"],
        ["reasonDetail", "reasonDetail"],
        ["ruleId", "ruleId"],
        ["errorCode", "errorCode"],
        ["experimentId", "experimentId"],
        ["flagId", "id"],
        ["flagVersion", "fv"],
        ["enum", "enum"],
        ["enum", "members"],
      ])
        if (f[from] != null && d[to] === undefined) d[to] = f[from];
      out[k] = d as unknown as KetBootstrap["flags"][string];
    }
    // The browser's identity key is "<anonymousId>|<appUserId>" (flags.ts), hashed the same way.
    return {
      version,
      contextHash: hash(`${anon ?? ""}|${uid ?? ""}`),
      ...(anon ? { anonymousId: anon } : {}),
      ...(uid ? { appUserId: uid } : {}),
      flags: out,
    };
  };

  const person = (e: { set?: Props; setOnce?: Props }): Partial<KpkEvent> => ({
    ...(e.set ? { set: e.set } : {}),
    ...(e.setOnce ? { set_once: e.setOnce } : {}),
  });

  return {
    capture: (e) =>
      capture(e.event, e, e.properties, { ...person(e), ...(e.unset ? { unset: e.unset } : {}) }),
    identify: (e) => capture("$identify", e, {}, person(e)),
    alias: (e) => capture("$create_alias", e, { $previous_id: e.previousId }),
    group: (e) =>
      capture(
        "$groupidentify",
        e,
        { $group_type: e.groupType, $group_key: e.groupKey },
        e.properties ? { set: e.properties } : {},
      ),
    flush: () => drain(),
    async shutdown(ms = 30_000) {
      closed = true;
      clearTimeout(timer);
      timer = undefined;
      const deadline = Date.now() + ms;
      for (;;) {
        await drain();
        const wait = Math.min(blockedFor(), deadline - Date.now());
        if (!pending() || wait <= 0 || Date.now() < pausedUntil) break;
        await new Promise((r) => setTimeout(r, wait));
      }
      const lost = queue.length + frames.reduce((n, f) => n + f.events.length, 0);
      if (lost) log(`shutdown: ${lost} events not delivered`);
    },
    users: { mintToken: mint },
    ai: { mintUserToken: mint },
    flags: { bootstrap },
  };
}
