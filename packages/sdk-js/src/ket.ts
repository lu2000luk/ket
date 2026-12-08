import { CONSENT_PRESENT, type KpkEvent, type Props } from "@ket/wire";
import { cleanUrl } from "./autocapture/url.ts";
import { loadAutocapture } from "./autocapture-hook.ts";
import { type ConsentCore, createConsent, type Decision, PURPOSES } from "./consent.ts";
import { createFlags, type FlagsInternal } from "./flags.ts";
import { buildFrame, type Identity, jsonBody, stamp, withUuids } from "./frame.ts";
import { type Counters, sanitize } from "./limits.ts";
import { type Frame, LsStore, MemStore, openIdb, type Store } from "./store.ts";
import type {
  AutocaptureOptions,
  CaptureOptions,
  ConsentBootstrap,
  ConsentMeta,
  ConsentMode,
  ConsentOptions,
  ConsentState,
  InAppMessage,
  Ket,
  KetConsent,
  KetEvent,
  KetOptions,
  KetPlugin,
  KetPluginApi,
  Purpose,
  UiHandle,
} from "./types.ts";
import {
  byteLen,
  clamp,
  DAY,
  hash,
  LIB_VERSION,
  newAnonymousId,
  sesForm,
  storage,
  timeoutSignal,
  tm,
  uuidv7,
  within,
} from "./util.ts";

export { LIB_VERSION };

const KPK = "application/vnd.ket.kpk";
const MAX_BATCH = 1000;
const HOLD_MAX = 100;
const HOLD_MS = 30_000;
const HOUR = 3_600_000;
const BACKOFF_BASE = 1000;
const BACKOFF_CAP = 300_000;
const MAX_AGE = 7 * DAY;
const BEACON_MAX = 60_000;
const RETRYABLE = new Set([404, 405, 408, 421, 429]);
const ASCII_TOKEN = /^[\x21-\x7e]{1,4096}$/;
const TOKEN_TIMEOUT = 10_000;
/** Sent whatever `sampleRate` says: dropping them would unlink identities. */
const UNSAMPLED = new Set([
  "$identify",
  "$create_alias",
  "$set",
  "$groupidentify",
  "$opt_in",
  "$consent",
]);
/** Proof records waiting to be sent while analytics is not granted (memory only). */
const MAX_PROOFS = 20;
/** 04 §13.2 signal (and value) for each 02 §14.3 `AIInteractionType`; other names pass as they are. */
const AI_SIGNAL: Record<string, [string, string?]> = {
  edit_prompt: ["edit"],
  thumbs_up: ["thumbs", "up"],
  thumbs_down: ["thumbs", "down"],
};

const instances = new Map<string, Ket>();

/** Persisted identity and preferences (one localStorage key). */
interface Persisted {
  aid?: string;
  uid?: string | null;
  sp?: Props;
  groups?: Record<string, string>;
  /** Legacy decision of optIn / optOut (before per-purpose consent): read, never written. */
  dec?: "granted" | "denied";
  /** The per-purpose consent decision (06 §5.3.2). */
  cd?: Decision;
  /** The last bootstrap mode while storing was allowed (opt_out), so a reload need not wait for it. */
  cm?: { m: ConsentMode; r: string | null; at: number };
}

interface Session {
  id: string;
  start: number;
  last: number;
}

const tokenExp = (t: string): number => {
  try {
    const p = t.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(p)).exp * 1000 || Number.POSITIVE_INFINITY;
  } catch {
    return Number.POSITIVE_INFINITY;
  }
};

const normalizeAutocapture = (a: KetOptions["autocapture"]): Required<AutocaptureOptions> => {
  const on = a === undefined || a === true;
  const g = (k: keyof AutocaptureOptions) => (typeof a === "object" ? (a[k] ?? true) : on);
  return {
    pageviews: g("pageviews"),
    clicks: g("clicks"),
    forms: g("forms"),
    rageClicks: g("rageClicks"),
    heatmaps: g("heatmaps"),
    webVitals: g("webVitals"),
    outboundLinks: g("outboundLinks"),
    downloads: g("downloads"),
    scrollDepth: g("scrollDepth"),
    deadClicks: g("deadClicks"),
  };
};

export function init(key: `ket_pk_${string}`, o: KetOptions): Ket {
  if (typeof key !== "string" || !key.startsWith("ket_pk_"))
    throw new TypeError("@ket/js: init needs a public key (ket_pk_…)");
  if (!o?.host) throw new TypeError("@ket/js: `host` is required (there is no default Ket domain)");
  const host = o.host.replace(/\/+$/, "");
  const reg = `${key}@${host}`;
  const existing = instances.get(reg);
  if (existing) return existing;

  const h = hash(reg);
  const co: ConsentOptions = typeof o.consent === "object" && o.consent ? o.consent : {};
  const legacy = typeof o.consent === "string" ? o.consent : undefined;
  // a fixed mode; null is auto (the region's, from the bootstrap). Legacy "pending" is opt_in,
  // "granted" / "denied" an app decision for every purpose.
  const fixed: ConsentMode | null =
    co.mode && co.mode !== "auto"
      ? co.mode
      : o.cookieless
        ? "cookieless"
        : legacy === "pending"
          ? "opt_in"
          : legacy === "granted" || legacy === "denied"
            ? "opt_out"
            : null;
  let cookieless = fixed === "cookieless";
  let persist = !cookieless && o.persistence !== "memory" && o.persistence !== "none";
  const flushAt = o.flushAt ?? 20;
  const flushMs = o.flushIntervalMs ?? 10_000;
  const idleMs = clamp(o.sessionIdleMinutes ?? 30, 5, 240) * 60_000;
  const rate = clamp(o.sampleRate ?? 1, 0, 1);
  let debugOn = !!o.debug;
  const log = (...a: unknown[]) => {
    if (debugOn) console.debug("[ket]", ...a);
  };
  const counters: Counters = { dropped: 0, retries: 0, dropped_values: 0 };
  const ls = storage("localStorage");
  const ss = storage("sessionStorage");
  const psKey = `ket:${h}:s`;
  const sesKey = `ket:${h}:ses`;

  // ---- identity, consent, session -------------------------------------------------------
  let ps: Persisted = {};
  if (persist) {
    try {
      ps = JSON.parse(ls.get(psKey) ?? "{}") ?? {};
    } catch {
      ps = {};
    }
  }
  let aid = ps.aid ?? o.bootstrap?.anonymousId ?? newAnonymousId();
  let uid: string | null = cookieless ? null : (ps.uid ?? null);
  let sp: Props = ps.sp ?? {};
  let groups: Record<string, string> = ps.groups ?? {};
  const tokens = new Map<string, string>();
  if (o.userToken && uid) tokens.set(uid, o.userToken);
  let cm = persist ? ps.cm : undefined;

  const cs: ConsentCore = createConsent({
    o: co,
    h,
    ls,
    psKey,
    persist,
    fixed,
    app: legacy === "granted" || legacy === "denied" ? legacy === "granted" : undefined,
    cached: cm && Date.now() - cm.at < DAY ? cm.m : null,
    respectGpc: co.respectGPC ?? o.respectGpc,
    ck: () => cookieless,
  });
  if (co.bootstrap) cs.resolve(co.bootstrap);
  const consentState = () => cs.state("analytics");
  // Nothing is stored before the user has decided (or the region needs no opt-in), nothing after a denial.
  const mayStore = () =>
    persist && consentState() === "granted" && (!!cs.live() || cs.resolved() === "opt_out");
  /** `decision`: set in this tab; otherwise a decision another tab stored wins. */
  const save = (decision = false) => {
    if (!decision) {
      const prev = cs.get();
      if (cs.adopt()) transition(prev);
    }
    const cd = cs.persisted();
    if (decision) cs.writeCookie();
    if (!persist && !cd) return;
    if (mayStore()) ls.set(psKey, JSON.stringify({ aid, uid, sp, groups, cd, cm }));
    else ls.set(psKey, cd ? JSON.stringify({ cd }) : null);
    if (persist && o.anonymousIdCookie && (mayStore() || consentState() === "denied"))
      aidCookie(o.anonymousIdCookie);
  };
  const aidCookie = (name: string) => {
    try {
      const secure = typeof location !== "undefined" && location.protocol === "https:";
      const v = mayStore() ? `${aid}; max-age=31536000` : "; expires=Thu, 01 Jan 1970 00:00:00 GMT";
      // biome-ignore lint/suspicious/noDocumentCookie: the Cookie Store API is not universal yet
      document.cookie = `${name}=${v}; path=/; SameSite=Lax${secure ? "; Secure" : ""}`;
    } catch {
      // No document: nothing to write.
    }
  };
  const consentBits = () => cs.bits();

  const valid = (x: Partial<Session> | null): Session | null =>
    x && typeof x.id === "string" && x.id && (x.start as number) > 0 && (x.last as number) > 0
      ? (x as Session)
      : null;
  /** The session cookie: shared by every tab of the site, unlike sessionStorage. */
  const readCookie = (): Session | null => {
    if (typeof document === "undefined") return null;
    const m = document.cookie.match(new RegExp(`(?:^|; )ket_ses_${h}=([^;]+)`));
    const [id, start, last] = (m?.[1] ?? "").split(".");
    return valid({ id, start: +start, last: +last });
  };
  let ses: Session | null = null;
  if (mayStore()) {
    try {
      ses = valid(JSON.parse(ss.get(sesKey) ?? "null")) ?? readCookie();
    } catch {
      ses = null;
    }
  }
  const sesCookie = (value: string, maxAge: number) => {
    try {
      const secure = typeof location !== "undefined" && location.protocol === "https:";
      // shortcut: host-only cookie; a cross-subdomain session needs a cookie domain option.
      // biome-ignore lint/suspicious/noDocumentCookie: the Cookie Store API is not universal yet
      document.cookie = `ket_ses_${h}=${value}; path=/; max-age=${maxAge}; SameSite=Lax${secure ? "; Secure" : ""}`;
    } catch {
      // No document: nothing to write.
    }
  };
  const forgetSession = () => {
    ses = null;
    ss.set(sesKey, null);
    if (persist) sesCookie("", 0);
  };
  const touch = (now: number): string => {
    // One session across tabs: a newer session another tab wrote to the cookie wins.
    if (mayStore()) {
      const c = readCookie();
      if (c && (!ses || c.last > ses.last)) ses = c;
    }
    if (!ses || now - ses.last > idleMs || now - ses.start > DAY)
      ses = { id: uuidv7(now), start: now, last: now };
    else ses.last = now;
    if (mayStore()) {
      ss.set(sesKey, JSON.stringify(ses));
      sesCookie(`${ses.id}.${ses.start}.${ses.last}`, DAY / 1000);
    }
    return ses.id;
  };

  const context: Props = {
    $lib: "web",
    $lib_version: LIB_VERSION,
    ...(o.appVersion ? { $app_version: o.appVersion } : {}),
    ...(o.client ? { $client: o.client } : {}),
    ...(typeof navigator !== "undefined" && navigator.language
      ? { $locale: navigator.language }
      : {}),
    ...(typeof screen !== "undefined" && screen.width
      ? { $screen_width: screen.width, $screen_height: screen.height }
      : {}),
    // 02 §3.5 bot signals: only when set, so ordinary browsers send nothing extra.
    ...(typeof navigator !== "undefined" && navigator.webdriver ? { $webdriver: true } : {}),
    ...(typeof navigator !== "undefined" && /headless/i.test(navigator.userAgent ?? "")
      ? { $headless: true }
      : {}),
  };

  // ---- queue --------------------------------------------------------------------------
  const queueName = `ket-${h}`;
  const openStore = async (): Promise<Store> => {
    if (!persist) return new MemStore();
    if (o.persistence !== "localStorage" && typeof indexedDB !== "undefined") {
      try {
        return await openIdb(queueName);
      } catch (e) {
        log("IndexedDB unavailable, using localStorage", e);
      }
    }
    // localStorage can exist and still throw (private windows): probe it before relying on it.
    if (!ls.set("ket:probe", "1")) return new MemStore();
    ls.set("ket:probe", null);
    return new LsStore(queueName);
  };
  // Opened on first use, so nothing is created before the user has consented.
  let storeCache: Promise<Store> | undefined;
  const getStore = () => {
    storeCache ??= openStore();
    return storeCache;
  };
  const hasLocks = () => typeof navigator !== "undefined" && !!navigator.locks;

  let stopped = false;
  let chain: Promise<unknown> = Promise.resolve();
  let hint = 0;
  let flushTimer: ReturnType<typeof setTimeout> | undefined;
  let retryTimer: ReturnType<typeof setTimeout> | undefined;
  let pausedUntil = 0;
  let unloading = false;
  let forceJson = false;
  let deflateOk = true;
  let capsAt = 0;
  let maxBatch = MAX_BATCH;
  const nextAt = new Map<string, number>();
  const attempts = new Map<string, number>();
  /** In-memory frame bytes with the IDENTITY section: tokens are never persisted with a frame. */
  const signed = new Map<string, { k: string; bytes: Uint8Array }>();
  const forget = (id: string) => {
    nextAt.delete(id);
    attempts.delete(id);
    signed.delete(id);
  };
  const eventCbs = new Set<(e: KetEvent) => void>();
  /** Frames created by this instance; any other frame found in the store has had a send before. */
  const fresh = new Set<string>();
  let held: { ev: KpkEvent; at: number }[] = [];

  const online = () => typeof navigator === "undefined" || navigator.onLine !== false;
  const useJson = () => o.wire === "json" || forceJson;

  const armFlush = () => {
    if (flushTimer || stopped) return;
    flushTimer = tm(() => {
      flushTimer = undefined;
      if (online()) void drain(true);
    }, flushMs);
  };
  const armRetry = (ms: number) => {
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = tm(
      () => {
        retryTimer = undefined;
        void drain(true);
      },
      Math.max(ms, 0),
    );
  };

  const enqueue = (ev: KpkEvent) => {
    chain = chain
      .then(async () => {
        const s = await getStore();
        // Without an atomic freeze (or a single sender) a re-batch needs explicit uuids.
        if ((s.explicit || !hasLocks()) && !ev.uuid) ev.uuid = uuidv7(ev.ts);
        counters.dropped += await s.put(ev);
        armFlush();
        if (++hint >= flushAt) void drain(false);
      })
      .catch((e) => log("could not persist an event", e));
  };

  const capture = (
    name: string,
    props?: Props,
    c: CaptureOptions & { app_user_id?: string; anonymous_id?: string; unset?: string[] } = {},
  ) => {
    if (stopped) return;
    const proof = name === "$consent";
    const state = consentState();
    if (state === "denied" && !proof) return;
    const sessionId = touch(Date.now());
    // Per session: the uuid's last 32 bits are random.
    const sampled = rate < 1 && !UNSAMPLED.has(name);
    if (sampled && Number.parseInt(sessionId.slice(-8), 16) / 2 ** 32 >= rate) return;
    const ev: KpkEvent = {
      event: name,
      ts: c.ts ?? Date.now(),
      ...(c.uuid ? { uuid: c.uuid } : {}),
      anonymous_id: c.anonymous_id ?? aid,
      app_user_id: c.app_user_id ?? uid,
      session_id: sessionId,
      context,
      consent: consentBits(),
      properties: { ...sp, ...props, ...(sampled ? { $sample_rate: rate } : {}) },
      ...(c.set ? { set: c.set } : {}),
      ...(c.setOnce ? { set_once: c.setOnce } : {}),
      ...(c.unset ? { unset: c.unset } : {}),
      ...(Object.keys(groups).length ? { groups: { ...groups } } : {}),
    };
    let out = sanitize(ev, counters, log);
    if (out && o.beforeSend && !proof) {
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
    for (const cb of eventCbs) {
      try {
        cb(out);
      } catch (e) {
        log("event listener threw", e);
      }
    }
    if (proof && state !== "granted") {
      out.uuid ??= uuidv7(out.ts);
      proofs = [...proofs, out].slice(-MAX_PROOFS);
      void sendProofs();
    } else if (state === "pending") {
      held = held.filter((x) => Date.now() - x.at < HOLD_MS).slice(-(HOLD_MAX - 1));
      held.push({ ev: out, at: Date.now() });
    } else enqueue(out);
  };

  // ---- sending ------------------------------------------------------------------------
  let draining: Promise<void> | null = null;
  let again = false;
  let forceNext = false;

  const drain = (force: boolean): Promise<void> => {
    if (stopped || consentState() !== "granted") return Promise.resolve();
    forceNext ||= force;
    if (draining) {
      again = true;
      return draining;
    }
    draining = (async () => {
      do {
        again = false;
        const f = forceNext;
        forceNext = false;
        await locked(() => pass(f));
        // Events a blocked or paused pass left behind are picked up by the next interval.
        if ((await (await getStore()).count()) > 0) armFlush();
      } while (again);
    })()
      .catch((e) => {
        // A failed store write (quota): back off instead of spinning on the same frame.
        log("send loop failed", e);
        armRetry(30_000);
      })
      .finally(() => {
        draining = null;
      });
    return draining;
  };

  const locked = async (fn: () => Promise<void>) => {
    if (!hasLocks()) return fn();
    await navigator.locks.request(`ket-send:${h}`, { ifAvailable: true }, async (lock) => {
      if (lock) await fn();
    });
  };

  const give = (f: Frame) => {
    for (const k of ["dropped", "retries", "dropped_values"] as const)
      counters[k] += f.stats?.[k] ?? 0;
  };
  const drop = async (s: Store, f: Frame, why: string) => {
    log(`batch ${f.id} dropped: ${why}`);
    await s.replace(f.id, []);
    counters.dropped += f.events.length;
    give(f);
    forget(f.id);
  };

  /** Replaces `f` by two frames split before event `mid` (413, or one token per JSON batch). */
  const split = async (s: Store, f: Frame, mid: number, now: number) => {
    const evs = withUuids(f.events, f.id);
    const halves = await Promise.all(
      [evs.slice(0, mid), evs.slice(mid)].map((part, i) =>
        buildFrame(part, {
          id: uuidv7(),
          identity: [],
          stats: i === 0 ? f.stats : null,
          now,
          deflate: deflateOk && !useJson(),
        }),
      ),
    );
    if (halves.some((x) => x === "big")) return drop(s, f, "cannot be split further");
    const [a, b] = halves.map((x, i) => ({
      ...(x as { frame: Frame }).frame,
      created: f.created + i,
    }));
    await s.replace(f.id, [a, b]);
    fresh.add(a.id);
    fresh.add(b.id);
    forget(f.id);
  };

  const identityFor = (evs: KpkEvent[]): Identity => {
    const out: Identity = [];
    for (const e of evs) {
      const u = e.app_user_id;
      const t = u ? tokens.get(u) : undefined;
      if (u && t && ASCII_TOKEN.test(t) && !out.some((x) => x.app_user_id === u))
        out.push({ app_user_id: u, token: t });
    }
    return out;
  };

  const ensureToken = async () => {
    const u = uid; // the token is filed under the user it was asked for, even if identify() races
    if (!o.getUserToken || !u) return;
    const t = tokens.get(u);
    if (t && tokenExp(t) - Date.now() > 60_000) return;
    try {
      // Bounded: it runs under the send lock.
      tokens.set(u, await within(Promise.resolve(o.getUserToken()), TOKEN_TIMEOUT));
    } catch (e) {
      log("getUserToken failed", e);
    }
  };

  /** Moves the oldest events into a frozen frame (without tokens: those are added at send). */
  const freeze = async (s: Store): Promise<"ok" | "empty" | "retry"> => {
    const { keys, events } = await s.pending(maxBatch);
    if (!keys.length) return "empty";
    const queueLen = await s.count();
    const id = uuidv7();
    for (let n = keys.length; ; n = Math.ceil(n / 2)) {
      const evs = events.slice(0, n);
      const snap = { ...counters };
      const stats: Record<string, number> = {};
      for (const k of ["dropped", "retries", "dropped_values"] as const)
        if (snap[k]) stats[k] = snap[k];
      const attach = Object.keys(stats).length > 0;
      if (attach) {
        stats.queue_len = queueLen;
        stats.oldest_ms = Math.max(0, Date.now() - Math.min(...evs.map((e) => e.ts)));
      }
      const r = await buildFrame(evs, {
        id,
        identity: [],
        stats: attach ? stats : null,
        now: Date.now(),
        deflate: deflateOk && o.wire !== "json",
      });
      if (r === "big") {
        if (n > 1) continue;
        // One event that no frame can hold: remove it instead of blocking the queue.
        const tomb: Frame = {
          id,
          created: Date.now(),
          events: [],
          bytes: new Uint8Array(),
          codec: 0,
          stats: null,
        };
        if (await s.freeze(keys.slice(0, 1), tomb)) {
          await s.replace(id, []);
          counters.dropped++;
        }
        return "retry";
      }
      if (!(await s.freeze(keys.slice(0, n), r.frame))) return "retry";
      for (const k of ["dropped", "retries", "dropped_values"] as const) counters[k] -= snap[k];
      counters.dropped_values += r.droppedValues;
      fresh.add(id);
      hint = 0;
      return "ok";
    }
  };

  const retryAfterMs = (res: Response): number => {
    const v = res.headers?.get("retry-after");
    if (!v) return 0;
    const sec = Number(v);
    const ms = Number.isFinite(sec) ? sec * 1000 : Date.parse(v) - Date.now();
    return Number.isFinite(ms) ? Math.max(0, ms) : 0;
  };

  /** The frame's bytes with one IDENTITY entry per user that has a token now (SDK_SPEC §2). */
  const bytesFor = async (f: Frame, ids: Identity): Promise<Uint8Array> => {
    if (!ids.length) return f.bytes;
    const k = JSON.stringify(ids);
    const c = signed.get(f.id);
    if (c?.k === k) return c.bytes;
    const r = await buildFrame(f.events, {
      id: f.id,
      identity: ids,
      stats: f.stats,
      now: Date.now(),
      deflate: f.codec !== 0,
    });
    if (r === "big") return f.bytes; // the tokens do not fit: sent unverified
    signed.set(f.id, { k, bytes: r.frame.bytes });
    return r.frame.bytes;
  };

  const post = async (f: Frame): Promise<Response | "beaconed" | null> => {
    await ensureToken();
    const ids = identityFor(f.events);
    const now = Date.now();
    const json = useJson();
    let body: Uint8Array | string;
    if (json) body = jsonBody(f, now, ids[0]?.token);
    else {
      body = await bytesFor(f, ids);
      stamp(body, now, (attempts.get(f.id) ?? 0) > 0 || !fresh.has(f.id));
    }
    const type = json ? "application/json" : KPK;
    const url = `${host}/i/v1/batch`;
    const size = typeof body === "string" ? byteLen(body) : body.length;
    try {
      return await fetch(url, {
        method: "POST",
        headers: { authorization: `Bearer ${key}`, "content-type": type },
        body: body as BodyInit,
        // keepalive carries a 64 KiB in-flight cap (SDK_SPEC.md §4).
        keepalive: unloading && size <= BEACON_MAX,
        // A black-holed request must not hold the send lock; an abort is a network error.
        signal: timeoutSignal(),
      });
    } catch (e) {
      log("send failed", e);
      if (unloading && typeof navigator?.sendBeacon === "function") {
        // The JSON form as text/plain: a beacon with a non-safelisted type is refused or
        // preflighted, and the edge parses any non-KPK body as JSON. No answer is possible:
        // the frame stays persisted and the next load resends it (same batch_id and uuids).
        const b = jsonBody(f, now, ids[0]?.token);
        if (
          byteLen(b) <= BEACON_MAX &&
          navigator.sendBeacon(`${url}?k=${key}`, new Blob([b], { type: "text/plain" }))
        )
          return "beaconed";
      }
      return null;
    }
  };

  const refreshCaps = async () => {
    capsAt = Date.now();
    try {
      const j = await (
        await fetch(`${host}/i/v1/capabilities`, { signal: timeoutSignal() })
      ).json();
      if (Array.isArray(j.kpk_versions)) forceJson = !j.kpk_versions.includes(1);
      if (Array.isArray(j.codecs)) deflateOk = j.codecs.includes("deflate-raw");
      if (Number.isSafeInteger(j.max_events) && j.max_events > 0)
        maxBatch = Math.min(MAX_BATCH, j.max_events);
    } catch (e) {
      log("capabilities unavailable", e);
    }
  };

  const pass = async (force: boolean) => {
    const s = await getStore();
    if (o.wire !== "json" && Date.now() - capsAt > DAY) void refreshCaps();
    for (let aborts = 0; ; ) {
      if (stopped || consentState() !== "granted" || !online() || Date.now() < pausedUntil) return;
      const f = (await s.frames())[0];
      if (!f) {
        const n = await s.count();
        if (!n || (!force && n < flushAt)) return;
        const r = await freeze(s);
        if (r === "empty") return;
        if (r === "retry" && ++aborts > 3) return;
        continue;
      }
      const now = Date.now();
      if (now - f.created > MAX_AGE) {
        await drop(s, f, "older than 7 days");
        continue;
      }
      if (!f.bytes.length) {
        // A tombstone left by a crash between freeze and replace.
        await drop(s, f, "empty frame");
        continue;
      }
      const wait = (nextAt.get(f.id) ?? 0) - now;
      if (wait > 0) return armRetry(wait);
      // The JSON body has one `user_token`: a batch of two identified users goes as two.
      if (useJson()) {
        const ids = identityFor(f.events);
        if (ids.length > 1) {
          await split(
            s,
            f,
            f.events.findIndex((e) => e.app_user_id === ids[1].app_user_id),
            now,
          );
          continue;
        }
      }

      const res = await post(f);
      if (res === "beaconed") return;
      const status = res ? res.status : 0;
      if (res?.ok) {
        const j = await res.json().catch(() => null);
        await s.replace(f.id, []);
        forget(f.id);
        if (j && "cfg_version" in j) flagsInst?.cfgVersion(j.cfg_version);
        continue;
      }
      if (status === 413) {
        if (f.events.length < 2) await drop(s, f, "a single event is over the size limit");
        else await split(s, f, Math.ceil(f.events.length / 2), now);
        continue;
      }
      if (status === 415) {
        deflateOk = false; // until the next capabilities refresh, an hour from now
        capsAt = Math.min(capsAt, Date.now() - DAY + HOUR);
        if (f.codec === 0 || useJson()) {
          await drop(s, f, "unsupported codec");
          continue;
        }
        signed.delete(f.id);
        const r = await buildFrame(withUuids(f.events, f.id), {
          id: f.id,
          identity: [],
          stats: f.stats,
          now,
          deflate: false,
        });
        if (r === "big") await drop(s, f, "cannot re-encode");
        else await s.replace(f.id, [{ ...r.frame, created: f.created }]);
        continue;
      }
      if (
        status === 400 &&
        !useJson() &&
        (await res?.text().catch(() => ""))?.includes("unsupported_wire_version")
      ) {
        forceJson = true; // until the next capabilities refresh; this batch is resent as JSON
        capsAt = Math.min(capsAt, Date.now() - DAY + HOUR);
        continue;
      }
      if (status === 401 || status === 403) {
        pausedUntil = Date.now() + HOUR;
        log(`ingest answered ${status}: sending paused for 1 h`);
        armRetry(HOUR);
        return;
      }
      if (status === 0 || status >= 500 || RETRYABLE.has(status)) {
        const n = attempts.get(f.id) ?? 0;
        attempts.set(f.id, n + 1);
        counters.retries++;
        const jitter = Math.random() * Math.min(BACKOFF_CAP, BACKOFF_BASE * 2 ** n);
        nextAt.set(f.id, Date.now() + Math.max(jitter, res ? retryAfterMs(res) : 0));
        continue;
      }
      await drop(s, f, `rejected with ${status}`);
    }
  };

  // ---- consent (06 §5.3) ---------------------------------------------------------------
  const release = () => {
    const now = Date.now();
    const bits = consentBits();
    for (const x of held) if (now - x.at < HOLD_MS) enqueue({ ...x.ev, consent: bits });
    held = [];
  };

  /**
   * What revoking analytics removes in this tab: held and queued events, the session, the flags
   * cache and the identity (a new anonymous id, no app user, no super properties or groups).
   */
  const denied = () => {
    held = [];
    forgetSession();
    if (persist) ls.set(flagsKey, null);
    if (o.flags?.disableWhenOptedOut) flagsInst?.reopen();
    aid = newAnonymousId();
    uid = null;
    sp = {};
    groups = {};
    if (storeCache) chain = chain.then(async () => (await getStore()).clear()).catch((e) => log(e));
  };

  const consentCbs = new Set<(s: ConsentState) => void>();
  /** Google Consent Mode v2 (`googleConsentMode`): `gtag('consent', 'update', …)`, else the dataLayer. */
  const gcm = (st: ConsentState) => {
    if (!co.googleConsentMode) return;
    const g = (p: Purpose) => (st[p] === "granted" ? "granted" : "denied");
    const ad = g("marketing");
    const u = {
      analytics_storage: g("analytics"),
      ad_storage: ad,
      ad_user_data: ad,
      ad_personalization: ad,
      personalization_storage: g("personalization"),
    };
    const w = globalThis as { gtag?: (...a: unknown[]) => void; dataLayer?: unknown[] };
    if (typeof w.gtag === "function") w.gtag("consent", "update", u);
    else {
      w.dataLayer ??= [];
      const dl = w.dataLayer;
      // gtag.js reads Arguments objects from the dataLayer, not arrays
      (function (..._a: unknown[]) {
        // biome-ignore lint/complexity/noArguments: gtag's own dataLayer format
        dl.push(arguments);
      })("consent", "update", u);
    }
  };
  const notify = () => {
    const st = cs.get();
    for (const cb of consentCbs) {
      try {
        cb(st);
      } catch (e) {
        log("consent listener threw", e);
      }
    }
    gcm(st);
    if (typeof window !== "undefined" && typeof CustomEvent !== "undefined")
      window.dispatchEvent(new CustomEvent("ket:consent", { detail: st }));
  };
  /** Applies a change of the analytics state: release held events, or wipe what a revoke removes. */
  const transition = (prev: ConsentState) => {
    const now = cs.state("analytics");
    if (now === "denied" && prev.analytics !== "denied") denied();
    else if (now === "granted" && prev.analytics !== "granted") {
      release();
      if (o.flags?.disableWhenOptedOut) flagsInst?.reopen();
      void drain(false);
    } else if (prev.analytics === "granted" && now === "pending") denied();
    notify();
  };

  // Proof records (`$consent`) are strictly necessary: sent even while analytics is denied, one by
  // one through `/i/v1/e`, memory only; a failed send is retried on the next decision or flush.
  let proofs: KpkEvent[] = [];
  let proving: Promise<void> | null = null;
  const sendProofs = (): Promise<void> => {
    proving ??= (async () => {
      while (proofs.length && !stopped) {
        try {
          const res = await fetch(`${host}/i/v1/e`, {
            method: "POST",
            headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
            body: JSON.stringify(proofs[0]),
            keepalive: true,
            signal: timeoutSignal(),
          });
          if (!res.ok && (res.status >= 500 || RETRYABLE.has(res.status))) return;
        } catch (e) {
          log("consent record not sent", e);
          return;
        }
        proofs = proofs.slice(1);
      }
    })().finally(() => {
      proving = null;
    });
    return proving;
  };

  let tcString: string | undefined;
  const decide = (
    update: Partial<Record<Purpose, boolean>>,
    meta: ConsentMeta = {},
    tc?: string,
  ) => {
    if (stopped) return;
    const prev = cs.get();
    const p = {} as Record<Purpose, boolean>;
    for (const k of PURPOSES) p[k] = update[k] ?? prev[k] === "granted";
    const d = cs.decide(p, tc);
    // the proof names who decided: a revoke wipes the identity in transition()
    const who = { anonymous_id: aid, ...(uid ? { app_user_id: uid } : {}) };
    transition(prev);
    save(true);
    const bv = meta.bannerVersion ?? cs.boot()?.banner?.version;
    const tcf = tc ?? tcString;
    capture(
      "$consent",
      {
        purposes: cs.get(),
        ...(d.pv ? { policy_version: d.pv } : {}),
        ...(bv ? { banner_version: bv } : {}),
        source: meta.source ?? "api",
        gpc: cs.gpc(),
        ...(tcf ? { tcf } : {}),
      },
      who,
    );
  };

  let readyDone: () => void = () => {};
  const ready = new Promise<void>((r) => {
    readyDone = r;
  });
  /** Applies a bootstrap answer (or its failure: null). */
  const resolved = (b: ConsentBootstrap | null) => {
    const prev = cs.get();
    cs.resolve(b);
    const m = cs.resolved();
    if (m === "cookieless" && !cookieless) {
      // the region is cookieless: nothing is stored from now on, identities become daily ids
      cookieless = true;
      const keep = held; // the edge replaces their ids with daily ones
      denied();
      held = keep;
      if (persist) ls.set(psKey, null);
      persist = false;
      storeCache = undefined;
    }
    cm =
      m === "opt_out" && !fixed
        ? { m, r: cs.boot()?.consent_region ?? null, at: Date.now() }
        : undefined;
    readyDone();
    transition(prev);
    save();
  };
  const fetchBoot = async () => {
    let b: ConsentBootstrap | null = null;
    try {
      const res = await fetch(`${host}/f/v1/bootstrap`, {
        headers: { authorization: `Bearer ${key}` },
        signal: timeoutSignal(5_000),
      });
      const j = res.ok ? await res.json() : null;
      if (j && typeof j.consent_mode === "string") b = j as ConsentBootstrap;
    } catch (e) {
      log("consent bootstrap unavailable", e);
    }
    if (stopped) readyDone();
    else resolved(b);
  };

  type TcData = {
    eventStatus?: string;
    gdprApplies?: boolean;
    tcString?: string;
    purpose?: { consents?: Record<string, boolean> };
  };
  /** IAB TCF v2 (`tcf: true`): the CMP's purposes 1+8/9, 1+7, 1+10 become a decision. */
  const listenTcf = () => {
    const tcf = (globalThis as { __tcfapi?: (...a: unknown[]) => void }).__tcfapi;
    if (typeof tcf !== "function") return log("tcf: no __tcfapi on the page");
    tcf("addEventListener", 2, (d: TcData | null, ok: boolean) => {
      if (!ok || !d || !["tcloaded", "useractioncomplete"].includes(d.eventStatus ?? "")) return;
      tcString = d.tcString;
      if (d.gdprApplies === false || !d.tcString || cs.live()?.tc === d.tcString) return;
      const c = d.purpose?.consents ?? {};
      const p1 = !!c[1];
      decide(
        {
          analytics: p1 && (!!c[8] || !!c[9]),
          marketing: p1 && !!c[7],
          personalization: p1 && !!c[10],
        },
        { source: "tcf" },
        d.tcString,
      );
    });
  };

  const every = (v: boolean) =>
    Object.fromEntries(PURPOSES.map((p) => [p, v])) as Record<Purpose, boolean>;
  const consent: KetConsent = {
    get: () => cs.get(),
    set: (update, meta) => decide(update ?? {}, meta),
    grantAll: (meta) => decide(every(true), meta),
    denyAll: (meta) => decide(every(false), meta),
    onChange(cb) {
      consentCbs.add(cb);
      return () => void consentCbs.delete(cb);
    },
    showSettings() {
      if (typeof window !== "undefined" && typeof CustomEvent !== "undefined")
        window.dispatchEvent(new CustomEvent("ket:consent-settings", { detail: { key } }));
    },
    get region() {
      return cs.boot()?.consent_region ?? null;
    },
    get mode() {
      const m = cs.resolved();
      return m === "unknown" ? null : m;
    },
    ready,
    get needsPrompt() {
      return cs.needsPrompt();
    },
    get banner() {
      return cs.boot()?.banner ?? null;
    },
    get decidedAt() {
      const d = cs.live();
      return d && d.at > 0 ? d.at : null;
    },
  };

  // Another tab decided: follow it, so this tab neither keeps sending nor undoes it on save().
  const onStorage = (e: StorageEvent) => {
    if (!persist || e.key !== psKey) return;
    const prev = cs.get();
    if (cs.adopt()) transition(prev);
  };

  // ---- plugins and lifecycle ----------------------------------------------------------
  const hideCbs = new Set<() => void>();
  const teardowns = new Set<() => void>();
  const hide = () => {
    for (const cb of hideCbs) {
      try {
        cb();
      } catch (e) {
        log("hide callback failed", e);
      }
    }
    unloading = true;
    // After the chain: events the hide callbacks just captured are in the store first.
    void chain
      .then(() => drain(true))
      .finally(() => {
        unloading = false;
      });
  };
  const onVis = () => {
    if (document.hidden) hide();
  };
  const onOnline = () => void drain(true);
  if (typeof window !== "undefined") {
    window.addEventListener("pagehide", hide);
    window.addEventListener("online", onOnline);
    window.addEventListener("storage", onStorage);
    document.addEventListener("visibilitychange", onVis);
  }

  // ---- flags (created on first use) ---------------------------------------------------
  let flagsInst: FlagsInternal | undefined;
  let inAppP: Promise<import("./in-app.ts").InApp> | undefined;
  const flagsKey = `ket:${h}:flags`;
  const getFlags = () =>
    (flagsInst ??= createFlags({
      host,
      key,
      cacheKey: flagsKey,
      mayCache: mayStore,
      identity: () => ({ anon: aid, uid }),
      token: () => (uid ? tokens.get(uid) : undefined),
      appVersion: o.appVersion,
      bootstrap: o.bootstrap,
      expose: (p) => capture("$flag_exposure", p),
      // Opted out: flags keep evaluating (unless disableWhenOptedOut), but no exposure is logged
      // or deduped, so the first read after an optIn is still exposed.
      mayExpose: () => consentState() !== "denied",
      disabled: () => !!o.flags?.disableWhenOptedOut && consentState() === "denied",
      messages: () => !!inAppP,
      message: (m) => void inAppP?.then((a) => a.streamed(m)),
      log,
    }));

  // ---- lazy chunks: crash capture and computed values ----------------------------------
  const crashOpts = o.crashes === false ? null : typeof o.crashes === "object" ? o.crashes : {};
  type Crash = import("./crash.ts").Crash;
  let crashP: Promise<Crash | undefined> | undefined;
  /** Loads the crash chunk; global handlers only when `crashes` is on. */
  const loadCrash = () =>
    (crashP ??= import("./crash.ts").then(
      (m) => {
        if (stopped) return undefined;
        let c: Crash | undefined;
        ket.use((api) => {
          c = m.createCrash(
            api,
            crashOpts ?? { globalHandlers: false, breadcrumbs: false },
            (crash) => {
              lastCrash = crash.event_id;
              const x = crash.exception?.at(-1);
              lastSummary = x ? `${x.type}: ${x.value}` : crash.message;
              // 06 §3.1: the crash report dialog after an unhandled crash, when the app opted in.
              if (
                fbo.crashDialog &&
                !crash.handled &&
                !crashDialogShown &&
                typeof window !== "undefined"
              ) {
                crashDialogShown = true;
                void ket.showReportDialog({ crashId: crash.event_id });
              }
            },
          );
          return c.off;
        });
        return c;
      },
      (e) => {
        log("crash chunk failed to load", e);
        return undefined;
      },
    ));
  const withCrash = (fn: (c: Crash) => void) => void loadCrash().then((c) => c && fn(c));
  let computedP: Promise<typeof import("./computed.ts")> | undefined;
  const loadComputed = () => (computedP ??= import("./computed.ts"));
  let internalApi: KetPluginApi | undefined;
  // ---- feedback (06 §3.1): sending and the widget (with @ket/ui) are lazy chunks ------------
  const fbo = o.feedback ?? {};
  let lastCrash: string | undefined;
  /** "Type: message" of that crash, for a custom crash dialog (19 §3). */
  let lastSummary: string | undefined;
  /** The crash dialog opens at most once per page load (a crash loop must not reopen it). */
  let crashDialogShown = false;
  let fbP: Promise<typeof import("./feedback.ts")> | undefined;
  const loadFb = () => (fbP ??= import("./feedback.ts"));
  type Widget = import("@ket/ui/feedback").FeedbackWidget;
  let widgetP: Promise<Widget> | undefined;
  const widget = () =>
    (widgetP ??= import("./feedback-widget.ts").then(
      (m) => {
        // with custom UIs on, the trigger opens through ket.feedback.open (a bound widget, else this one)
        const w = m.feedbackWidget(
          ket,
          uiOn ? { ...fbo.widget, onTrigger: () => void ket.feedback.open() } : fbo.widget,
        );
        teardowns.add(w.destroy);
        if (uiOn && w.trigger) teardowns.add(ket.ui.intent(w.trigger, "feedback_widget"));
        return w;
      },
      (e) => {
        widgetP = undefined; // a later open retries the chunk
        throw e;
      },
    ));

  // ---- surveys (06 §3.5): the check and the renderer (@ket/ui/survey) are one lazy chunk ----
  let surveysP: Promise<typeof import("./surveys.ts")> | undefined;
  const loadSurveys = () => (surveysP ??= import("./surveys.ts"));
  let shownSurvey: import("@ket/ui/survey").SurveyHandle | undefined;

  // ---- in-app messages (05 §11.6): triggers, the renderer and the micro-evaluator are one lazy chunk ----
  const msgCbs = new Set<(m: InAppMessage) => boolean | void>();
  const loadInApp = () =>
    (inAppP ??= import("./in-app.ts").then(
      (m) => {
        const a = m.createInApp(api(), {
          listeners: msgCbs,
          options: o.messages ?? {},
          surveys: loadSurveys,
        });
        teardowns.add(a.destroy);
        // the client flag stream carries eligibility changes (`message` events) from now on
        if (flagsInst) flagsInst.reopen();
        else getFlags();
        return a;
      },
      (e) => {
        inAppP = undefined; // a later call retries the chunk
        throw e;
      },
    ));

  // ---- custom UIs (19 §7): the loader is a lazy chunk, loaded only with `options.ui` ----
  type UiInst = import("./types.ts").KetUi;
  let uiInst: UiInst | undefined;
  let uiP: Promise<UiInst> | undefined;
  const uiOn = !!o.ui && typeof document !== "undefined";
  const loadUi = () =>
    (uiP ??= import("./ui.ts").then((m) => {
      uiInst = m.createUi(api());
      return uiInst;
    }));
  const withUi = async <T>(fn: (u: UiInst) => T | Promise<T>, off: () => T | Promise<T>) =>
    uiOn ? fn(await loadUi()) : off();
  // 19 §3: a bound feedback widget or crash dialog of the UI Kit replaces the built-in one, which is its fallback;
  // its actions send through ket.feedback (the same envelope endpoint)
  type FbOpen = import("@ket/ui/feedback").OpenOptions;
  type FbSubmit = {
    kind?: string;
    text?: string;
    message?: string;
    sentiment?: string;
    email?: string;
    screenshot?: Blob;
  };
  let customFb: UiHandle | undefined; // the open custom feedback widget or crash dialog
  const openFeedback = async (op: FbOpen = {}) => {
    const crash = op.mode === "crash";
    const slot = crash ? "crash_dialog" : "feedback_widget";
    const builtin = async () => (await widget()).open(op);
    if (!uiOn || typeof document === "undefined") return builtin();
    const u = await loadUi();
    await u.ready();
    if (!u.descriptor(slot)) return builtin();
    const submit = (r: FbSubmit = {}) =>
      ket.feedback.send({
        message: r.text ?? r.message ?? "",
        kind: crash ? "bug" : (r.kind ?? op.kind),
        sentiment: r.sentiment ?? op.sentiment,
        email: r.email ?? op.email,
        screenshot: crash ? undefined : r.screenshot,
        links: op.links,
        metadata: op.metadata,
        source: op.source ?? (crash ? "crash_dialog" : "widget"),
      });
    const common = { title: op.title, subtitle: op.subtitle, email: op.email };
    customFb = await u.show(slot, {
      props: crash
        ? { ...common, crashId: op.links?.crashId ?? null, summary: lastSummary ?? "" }
        : {
            ...common,
            config: await ket.feedback.config().catch(() => null),
            kind: op.kind,
            sentiment: op.sentiment,
            message: op.message,
          },
      actions: {
        submit,
        close: () => {},
        dismiss: () => {},
        ...(crash
          ? {}
          : {
              captureScreenshot: (o?: { mask?: string }) =>
                import("@ket/ui/feedback").then((m) =>
                  m.captureScreenshot({ ...fbo.widget, ...o }),
                ),
            }),
      },
      closeOn: ["submit", "close", "dismiss"],
      fallback: builtin,
    });
  };

  const identityChanged = (clear = false) => {
    void inAppP?.then((a) => a.reset());
    // variants of custom UIs are per user
    if (uiInst) void uiInst.refresh();
    if (!flagsInst) return;
    if (clear) flagsInst.clear();
    void ensureToken().then(() => flagsInst?.reopen());
  };

  const ket: Ket = {
    track(event, properties, c) {
      if (typeof event === "string" && event.startsWith("$"))
        return log(`"${event}": names starting with $ are reserved`);
      capture(event, properties, c);
    },
    identify(id, set, setOnce, c) {
      if (cookieless) return log("identify is disabled in cookieless mode");
      if (typeof id !== "string" || !id) return log("identify needs an app user id");
      if (uid && uid !== id)
        log("identify as a different user without reset(): call reset() on logout");
      if (c?.userToken) tokens.set(id, c.userToken);
      const changed = uid !== id;
      uid = id;
      save();
      if (changed || set || setOnce) capture("$identify", {}, { set, setOnce });
      if (changed) identityChanged();
    },
    alias(newId, previousId) {
      if (cookieless) return log("alias is disabled in cookieless mode");
      capture("$create_alias", { $previous_id: previousId ?? aid }, { app_user_id: newId });
    },
    group(type, k, properties) {
      groups = { ...groups, [type]: k };
      save();
      capture("$groupidentify", { $group_type: type, $group_key: k }, { set: properties });
    },
    page(properties) {
      const doc = typeof document !== "undefined" ? document : undefined;
      capture("$pageview", {
        ...(typeof location !== "undefined" ? { $current_url: cleanUrl(location.href) } : {}),
        ...(doc ? { $title: doc.title, $referrer: cleanUrl(doc.referrer) } : {}),
        ...properties,
      });
    },
    setUserProperties(set, setOnce, unset) {
      capture("$set", {}, { set, setOnce, unset });
    },
    setOnce: (props) => ket.setUserProperties(undefined, props),
    unset: (keys) => ket.setUserProperties(undefined, undefined, keys),
    register(props) {
      sp = { ...sp, ...props };
      save();
    },
    registerOnce(props) {
      sp = { ...props, ...sp };
      save();
    },
    unregister(k) {
      const { [k]: _, ...rest } = sp;
      sp = rest;
      save();
    },
    get superProperties() {
      return { ...sp };
    },
    get groups() {
      return { ...groups };
    },
    resetGroups(type) {
      if (type === undefined) groups = {};
      else {
        const { [type]: _, ...rest } = groups;
        groups = rest;
      }
      save();
    },
    reset() {
      uid = null;
      aid = newAnonymousId();
      sp = {};
      groups = {};
      // Tokens stay: events of the old user still queued are verified with them when frozen.
      forgetSession();
      save();
      identityChanged(true);
    },
    optIn() {
      consent.grantAll({ source: "api" });
      capture("$opt_in");
    },
    // keeps the decision only: the anonymous id and super properties are gone
    optOut: () => consent.denyAll({ source: "api" }),
    hasOptedOut: () => consentState() === "denied",
    hasOptedIn: () => consentState() === "granted" && !!cs.live(),
    consent,
    async forgetMe() {
      try {
        await o.onForgetMe?.({ anonymousId: aid, appUserId: uid });
      } catch (e) {
        log("onForgetMe failed", e);
      }
      held = [];
      if (storeCache)
        chain = chain.then(async () => (await getStore()).clear()).catch((e) => log(e));
      await chain;
      forgetSession();
      if (persist) ls.set(flagsKey, null);
      uid = null;
      aid = newAnonymousId();
      sp = {};
      groups = {};
      save();
      identityChanged(true);
    },
    async flush() {
      await ready;
      await chain;
      await sendProofs();
      await drain(true);
    },
    async shutdown() {
      await ket.flush();
      stopped = true;
      clearTimeout(flushTimer);
      clearTimeout(retryTimer);
      if (typeof window !== "undefined") {
        window.removeEventListener("pagehide", hide);
        window.removeEventListener("online", onOnline);
        window.removeEventListener("storage", onStorage);
        document.removeEventListener("visibilitychange", onVis);
      }
      for (const t of teardowns) t();
      flagsInst?.destroy();
      instances.delete(reg);
    },
    debug(on = true) {
      debugOn = on;
    },
    setUserToken(t) {
      if (!uid) return;
      if (t) tokens.set(uid, t);
      else tokens.delete(uid);
    },
    get anonymousId() {
      return aid;
    },
    get appUserId() {
      return uid;
    },
    get sessionId() {
      if (!ses) touch(Date.now());
      return sesForm((ses as Session).id);
    },
    sessionHeaders: () => ({ "x-ket-session": ket.sessionId }),
    get flags() {
      return getFlags();
    },
    computed: {
      get: async (k, c) => (await loadComputed()).get(api(), k, c),
      subscribe(keys, cb, c) {
        let off: (() => void) | undefined;
        let gone = false;
        const stop = () => {
          gone = true;
          teardowns.delete(stop);
          off?.();
        };
        teardowns.add(stop);
        void loadComputed().then((m) => {
          if (!gone) off = m.subscribe(api(), keys, cb as never, c);
        });
        return stop;
      },
    },
    captureException(error, props) {
      const ts = Date.now();
      withCrash((c) => c.capture(error, props, ts));
    },
    captureMessage(message, level) {
      const ts = Date.now();
      withCrash((c) => c.message(message, level, ts));
    },
    addBreadcrumb(b) {
      const ts = b.ts ?? Date.now();
      withCrash((c) => c.crumb({ ...b, ts }));
    },
    feedback: {
      send: async (f) => (await loadFb()).send(api(), f),
      config: async () => (await loadFb()).config(api()),
      open: (op) => openFeedback(op),
      close: () => {
        void customFb?.close();
        customFb = undefined;
        void widgetP?.then((w) => w.close());
      },
    },
    surveys: {
      check: async () => (await loadSurveys()).check(api()),
      async show(survey, op) {
        if (typeof document === "undefined") return false;
        const m = await loadSurveys();
        const s = survey ?? (await m.check(api()));
        if (!s || stopped) return false;
        shownSurvey?.destroy();
        const so = { ...o.surveys?.widget, ...op };
        // a survey with a UI Kit template (19 §9.2) renders through the UI loader; the built-in one is its fallback
        const served = s as import("./surveys.ts").ServedSurvey;
        const h =
          uiOn && served.ui?.template
            ? await m.showCustom(ket, await loadUi(), served, so)
            : m.show(ket, served, so);
        shownSurvey = h;
        teardowns.add(h.destroy);
        return true;
      },
      close: () => shownSurvey?.close(),
    },
    messages: {
      onMessage(cb) {
        msgCbs.add(cb);
        if (typeof window !== "undefined")
          void loadInApp().catch((e) => log("in-app chunk failed", e));
        return () => void msgCbs.delete(cb);
      },
      show: async (k) => (await loadInApp()).show(k),
      open: async (m) => (await loadInApp()).open(m),
      inbox: async () => (await loadInApp()).inbox(),
      async eligible() {
        const a = await loadInApp();
        await a.ready;
        return a.eligible();
      },
      refresh: async () => (await loadInApp()).refresh(),
      shown: (id) => void loadInApp().then((a) => a.shown(id)),
      clicked: (id, b) => void loadInApp().then((a) => a.clicked(id, b)),
      dismissed: (id) => void loadInApp().then((a) => a.dismissed(id)),
    },
    ui: {
      ready: () =>
        withUi(
          (u) => u.ready(),
          () => undefined,
        ),
      descriptor: (slot) => uiInst?.descriptor(slot) ?? null,
      prefetch: (slot) =>
        withUi(
          (u) => u.prefetch(slot),
          () => undefined,
        ),
      eligible: (slot) =>
        void withUi(
          (u) => u.eligible(slot),
          () => undefined,
        ),
      intent(el, slot) {
        let off: (() => void) | undefined;
        let gone = false;
        void withUi(
          (u) => {
            if (!gone) off = u.intent(el, slot);
          },
          () => undefined,
        );
        return () => {
          gone = true;
          off?.();
        };
      },
      show: (slot, op) =>
        withUi(
          (u) => u.show(slot, op),
          async () => {
            await op?.fallback?.();
            return { custom: false, update() {}, close: async () => {} };
          },
        ),
      load: (d) =>
        withUi(
          (u) => u.load(d),
          () => undefined,
        ),
      refresh: () =>
        withUi(
          (u) => u.refresh(),
          () => undefined,
        ),
    },
    showReportDialog(op = {}) {
      const crashId = op.crashId ?? lastCrash;
      return ket.feedback.open({
        ...op,
        mode: "crash",
        links: { ...op.links, ...(crashId ? { crashId } : {}) },
      });
    },
    ai: {
      headers(c) {
        const t = uid ? tokens.get(uid) : undefined;
        return {
          ...(uid ? { "ket-user-id": uid } : {}),
          "ket-session-id": ket.sessionId,
          ...(c?.conversationId ? { "ket-conversation-id": c.conversationId } : {}),
          ...(t ? { "ket-user-token": t } : {}),
          // 06 §5.3.3 step 4: ai_logging decides whether the AI proxy stores bodies; only a recorded state
          ...(consentBits() & CONSENT_PRESENT ? { "ket-consent": String(consentBits()) } : {}),
        };
      },
      trackInteraction(i) {
        const [signal, value] = AI_SIGNAL[i.type] ?? [i.type];
        const v = value ?? i.value;
        capture("$ai_interaction", {
          $ai_conversation_id: i.conversationId,
          ...(i.messageId ? { $ai_message_id: i.messageId } : {}),
          signal,
          ...(v !== undefined ? { value: v } : {}),
          ...(i.comment ? { comment: i.comment } : {}),
          ...(i.dwellMs !== undefined ? { ms: i.dwellMs } : {}),
          ...(i.charsCopied !== undefined ? { chars: i.charsCopied } : {}),
        });
      },
    },
    use(plugin: KetPlugin) {
      const off = plugin(mkApi());
      if (!off) return () => {};
      teardowns.add(off);
      return () => {
        teardowns.delete(off);
        off();
      };
    },
  };
  function mkApi(): KetPluginApi {
    return {
      ket,
      options: o,
      autocapture: normalizeAutocapture(o.autocapture),
      capture: (n, p, c) => capture(n, p, c),
      onHide(cb) {
        hideCbs.add(cb);
        return () => void hideCbs.delete(cb);
      },
      onEvent(cb) {
        eventCbs.add(cb);
        return () => void eventCbs.delete(cb);
      },
      now: () => Date.now(),
      state: () => ({
        host,
        key,
        consent: consentState(),
        consentBits: consentBits(),
        anonymousId: aid,
        appUserId: uid,
        // A getter: reading the state must not start a session.
        get sessionId() {
          return ses?.id ?? touch(Date.now());
        },
        userToken: uid ? tokens.get(uid) : undefined,
        activeFlags: flagsInst?.active() ?? {},
      }),
      log,
    };
  }
  const api = () => (internalApi ??= mkApi());
  instances.set(reg, ket);

  // Persisted frames from an earlier load are sent now. A denied state clears what is left, and
  // opens the database only when it exists (deleting it would wait on other tabs' connections).
  const state0 = consentState();
  if (state0 === "denied") {
    if (persist) {
      ls.set(queueName, null);
      const idb = globalThis.indexedDB as
        | (IDBFactory & { databases?: () => Promise<{ name?: string }[]> })
        | undefined;
      void (async () => {
        const dbs = idb?.databases ? await idb.databases() : undefined;
        if (dbs ? dbs.some((d) => d.name === queueName) : !!idb) await (await getStore()).clear();
      })().catch((e) => log("could not clear the queue", e));
    }
  } else if (state0 === "granted") {
    if (o.wire !== "json") void refreshCaps();
    void getStore().then(async (s) => {
      if ((await s.count()) + (await s.frames()).length > 0) {
        armFlush();
        void drain(false);
      }
    });
  }
  save();
  if (fixed || co.bootstrap) readyDone();
  else void fetchBoot();
  if (co.tcf) listenTcf();
  if (cs.live()) gcm(cs.get());
  for (const p of o.plugins ?? []) ket.use(p);
  const ac = normalizeAutocapture(o.autocapture);
  if (Object.values(ac).some(Boolean))
    void loadAutocapture().then((p) => p && !stopped && ket.use(p));
  if (crashOpts && typeof window !== "undefined") void loadCrash();
  if (o.messages?.auto && typeof document !== "undefined")
    void loadInApp().catch((e) => log("in-app chunk failed", e));
  if (uiOn) void loadUi().catch((e) => log("UI loader failed to load", e));
  if (o.surveys?.auto && typeof document !== "undefined")
    void ket.surveys.show().catch((e) => log("survey check failed", e));
  if (fbo.widget?.trigger && typeof document !== "undefined")
    void widget().catch((e) => log("feedback widget failed to load", e));
  return ket;
}
