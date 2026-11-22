// Browser crash capture (06 §2.1, §2.2, §2.8): a lazy chunk the core loads at init (when
// `crashes` is on) or on the first `captureException`.
//
// - Global handlers: `error` and `unhandledrejection` listeners on window (not `window.onerror`,
//   so handlers the app set keep working); `console.error` as a crash when `consoleErrors`.
// - Stacks: Chrome/Edge (`at fn (url:l:c)`), Firefox and Safari (`fn@url:l:c`) lines become
//   frames, oldest first; `in_app` is "same origin as the page". `Error.cause` chains become
//   several exceptions, innermost first (06 §2.2.2).
// - Breadcrumbs (the last 100): every analytics event the client accepted (`event`, a `$pageview`
//   is `navigation`), clicks (element tag, id and classes only: no text), history navigation,
//   console calls, fetch/XHR as `METHOD url status` (no bodies, no query), `ReportingObserver`
//   deprecations, interventions and CSP violations.
// - Each crash is one `ket.crash` item in its own envelope, `POST /i/v1/envelope`. Identifiers
//   (`user`, `session_id`, the user token) go only when consent is granted; the consent bits are
//   in the envelope header. `$active_flags` (05 §7.1) is in `extra`.
// - Limits: the same crash (type, message and top frame) at most once per 5 s, 30 crashes per
//   minute; failed sends wait in a queue of 30 (persisted in localStorage when the client may
//   store, without the token), retried with backoff (30 s doubling to 5 min, `Retry-After`).
import { cleanUrl } from "./autocapture/url.ts";
import type {
  Breadcrumb,
  CrashFrame,
  CrashOptions,
  KetCrash,
  KetPluginApi,
  Props,
} from "./types.ts";
import { byteLen, hash, isObj, LIB_VERSION, storage, timeoutSignal, tm, uuidv7 } from "./util.ts";

export interface Crash {
  capture(error: unknown, props: Props | undefined, ts: number): void;
  message(msg: string, level: KetCrash["level"] | undefined, ts: number): void;
  crumb(b: Breadcrumb): void;
  off(): void;
}

const MAX_CRUMBS = 100;
const MAX_QUEUE = 30;
const MAX_FRAMES = 250;
const MAX_CHAIN = 10;
const PER_MIN = 30;
const SAME_MS = 5000;
const RETRY_MIN = 30_000;
const RETRY_MAX = 300_000;
const KEEPALIVE_MAX = 60_000;
const CHROME = /^\s*at (?:(?:async )?(.+?) \()?(.+?):(\d+):(\d+)\)?\s*$/;
const GECKO = /^\s*(.*?)@(.+?):(\d+):(\d+)\s*$/;

const str = (v: unknown, max = 200): string => {
  let s: string;
  try {
    s =
      typeof v === "string"
        ? v
        : v instanceof Error
          ? `${v.name}: ${v.message}`
          : JSON.stringify(v);
  } catch {
    s = String(v);
  }
  return String(s ?? v).slice(0, max);
};

/** Stack text to frames, oldest call first (06 §2.2.2). Lines in no known format are skipped. */
export function parseStack(stack: string | undefined): CrashFrame[] {
  const origin = typeof location !== "undefined" ? location.origin : "";
  const out: CrashFrame[] = [];
  for (const line of (stack ?? "").split("\n")) {
    const m = CHROME.exec(line) ?? (line.includes("@") ? GECKO.exec(line) : null);
    if (!m) continue;
    const abs = m[2];
    out.push({
      ...(m[1] ? { function: m[1] } : {}),
      abs_path: abs,
      lineno: +m[3],
      colno: +m[4],
      in_app: !!origin && abs.startsWith(origin),
    });
  }
  return out.reverse().slice(-MAX_FRAMES);
}

const exceptionOf = (e: unknown, mechanism: string, handled: boolean) => {
  const err = e instanceof Error ? e : undefined;
  const frames = parseStack(err?.stack);
  return {
    type: err ? err.name || err.constructor?.name || "Error" : "Error",
    value: err
      ? err.message
      : mechanism === "onunhandledrejection"
        ? `Non-Error promise rejection: ${str(e, 1000)}`
        : str(e, 1000),
    mechanism: { type: mechanism, handled },
    ...(frames.length ? { stacktrace: { frames } } : {}),
  };
};

/** The tag, id and up to 3 classes of an element: no text, no attributes. */
const describe = (el: Element): string => {
  let s = el.tagName.toLowerCase();
  if (el.id) s += `#${el.id}`;
  for (const c of Array.from(el.classList).slice(0, 3)) s += `.${c}`;
  return s;
};

const pathOf = (url: string): string => {
  try {
    const u = new URL(url, location.href);
    return u.origin === location.origin ? u.pathname : `${u.origin}${u.pathname}`;
  } catch {
    return cleanUrl(url).split("?")[0];
  }
};

/** `onSent`: each crash queued for sending (the core keeps the last id for the report dialog). */
export function createCrash(
  api: KetPluginApi,
  opts: CrashOptions,
  onSent?: (c: KetCrash) => void,
): Crash {
  const o = api.options;
  const host = o.host.replace(/\/+$/, "");
  const ls = storage("localStorage");
  const qKey = `ket:${hash(`${api.state().key}@${host}`)}:crashes`;
  const persist = () =>
    !o.cookieless &&
    o.persistence !== "memory" &&
    o.persistence !== "none" &&
    api.state().consent === "granted";
  const rate = Math.min(1, Math.max(0, opts.sampleRate ?? 1));
  let crumbs: Breadcrumb[] = [];
  let queue: KetCrash[] = [];
  let sending = false;
  let retryMs = RETRY_MIN;
  let retryT: ReturnType<typeof setTimeout> | undefined;
  let last = { k: "", t: -SAME_MS };
  let minute = { t: 0, n: 0 };
  let inside = false;
  const offs: (() => void)[] = [];

  const crumb = (b: Breadcrumb) => {
    crumbs.push(b);
    if (crumbs.length > MAX_CRUMBS) crumbs = crumbs.slice(-MAX_CRUMBS);
  };

  const save = () => {
    if (persist()) ls.set(qKey, queue.length ? JSON.stringify(queue) : null);
    else ls.set(qKey, null);
  };

  const envelope = (c: KetCrash): string => {
    const st = api.state();
    const payload = JSON.stringify(c);
    // The token proves the crash's own user only, so it is added for that user at send time.
    const token =
      st.consent === "granted" && c.user?.app_user_id && c.user.app_user_id === st.appUserId
        ? st.userToken
        : undefined;
    const head = {
      event_id: c.event_id,
      sent_at: new Date(api.now()).toISOString(),
      sdk: { name: "ket.js", version: LIB_VERSION },
      consent: st.consentBits,
      ...(token ? { user_token: token } : {}),
    };
    const item = { type: "ket.crash", length: byteLen(payload), content_type: "application/json" };
    return `${JSON.stringify(head)}\n${JSON.stringify(item)}\n${payload}\n`;
  };

  /** One envelope: "ok" (accepted or rejected for good) or the ms to wait before a retry. */
  const post = async (c: KetCrash, unloading = false): Promise<"ok" | number> => {
    const body = envelope(c);
    try {
      const res = await fetch(`${host}/i/v1/envelope`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${api.state().key}`,
          "content-type": "application/x-ket-envelope",
        },
        body,
        keepalive: unloading && byteLen(body) <= KEEPALIVE_MAX,
        signal: timeoutSignal(),
      });
      if (res.ok || (res.status < 500 && res.status !== 429 && res.status !== 408)) {
        if (!res.ok) api.log(`crash ${c.event_id} rejected with ${res.status}`);
        return "ok";
      }
      const ra = Number(res.headers?.get("retry-after"));
      return Number.isFinite(ra) && ra > 0 ? ra * 1000 : retryMs;
    } catch (e) {
      api.log("crash send failed", e);
      return retryMs;
    }
  };

  const pump = async (unloading = false) => {
    if (sending) return;
    sending = true;
    try {
      while (queue.length) {
        const r = await post(queue[0], unloading);
        if (r !== "ok") {
          clearTimeout(retryT);
          retryT = tm(() => void pump(), Math.max(r, retryMs));
          retryMs = Math.min(RETRY_MAX, retryMs * 2);
          break;
        }
        queue.shift();
        retryMs = RETRY_MIN;
        save();
      }
    } finally {
      sending = false;
    }
  };

  const send = (c: KetCrash) => {
    const out = opts.beforeSend ? safe(() => opts.beforeSend?.(c), c) : c;
    if (!out) return api.log("crash dropped by beforeSend");
    queue.push(out);
    // shortcut: drops are not reported as a `client_report` item yet; add one with crash quotas.
    // queue[0] is in flight while sending: drop the oldest unsent crash instead.
    if (queue.length > MAX_QUEUE) queue.splice(sending ? 1 : 0, queue.length - MAX_QUEUE);
    save();
    void pump();
    onSent?.(out);
  };

  const safe = <T>(f: () => T, fallback: T): T => {
    try {
      return f();
    } catch (e) {
      api.log("crash beforeSend threw; crash kept", e);
      return fallback;
    }
  };

  const build = (
    ts: number,
    level: KetCrash["level"],
    handled: boolean,
    exception: KetCrash["exception"] | undefined,
    message: string | undefined,
    props: Props = {},
  ): KetCrash | null => {
    const st = api.state();
    const first = exception?.at(-1);
    const k = `${first?.type}|${first?.value ?? message}|${JSON.stringify(first?.stacktrace?.frames.at(-1) ?? null)}`;
    const text = first ? `${first.type}: ${first.value}` : (message ?? "");
    if (
      (opts.ignoreErrors ?? []).some((p) =>
        typeof p === "string" ? text.includes(p) : p.test(text),
      )
    )
      return null;
    if (k === last.k && ts - last.t < SAME_MS) return null;
    if (ts - minute.t > 60_000) minute = { t: ts, n: 0 };
    if (++minute.n > PER_MIN) return null;
    if (rate < 1 && Math.random() >= rate) return null;
    last = { k, t: ts };
    const { tags, fingerprint, level: _l, handled: _h, ...extra } = props;
    const granted = st.consent === "granted";
    const release = o.release ?? o.appVersion;
    const nav = typeof navigator !== "undefined" ? navigator : undefined;
    return {
      event_id: uuidv7(ts),
      timestamp: ts,
      platform: "javascript",
      level,
      handled,
      ...(release ? { release } : {}),
      ...(o.dist ? { dist: o.dist } : {}),
      ...(o.environment ? { environment: o.environment } : {}),
      ...(o.client ? { client: o.client } : {}),
      ...(Array.isArray(fingerprint) ? { fingerprint: fingerprint.map(String) } : {}),
      ...(exception ? { exception } : {}),
      ...(message !== undefined ? { message } : {}),
      breadcrumbs: crumbs.slice(),
      contexts: {
        ...(o.appVersion ? { app: { app_version: o.appVersion } } : {}),
        culture: {
          ...(nav?.language ? { locale: nav.language } : {}),
          timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
        },
        ...(typeof window !== "undefined"
          ? {
              device: {
                screen_width: screen.width,
                screen_height: screen.height,
                viewport_width: window.innerWidth,
                viewport_height: window.innerHeight,
              },
            }
          : {}),
      },
      tags: isObj(tags)
        ? Object.fromEntries(Object.entries(tags).map(([a, b]) => [a, String(b)]))
        : {},
      extra: {
        ...extra,
        ...(Object.keys(st.activeFlags).length ? { $active_flags: st.activeFlags } : {}),
      },
      ...(typeof location !== "undefined" ? { request: { url: cleanUrl(location.href) } } : {}),
      // 06 §2.1: identifiers follow consent; without a grant the crash is anonymous.
      ...(granted
        ? {
            user: {
              anonymous_id: st.anonymousId,
              ...(st.appUserId ? { app_user_id: st.appUserId } : {}),
            },
            session_id: st.sessionId,
          }
        : {}),
    };
  };

  const capture = (
    error: unknown,
    props: Props | undefined,
    ts: number,
    mechanism = "generic",
    handled = props?.handled !== false,
  ) => {
    const chain: unknown[] = [];
    for (let e: unknown = error; e !== undefined && chain.length < MAX_CHAIN; ) {
      if (chain.includes(e)) break;
      chain.push(e);
      e = e instanceof Error ? (e as { cause?: unknown }).cause : undefined;
    }
    // Innermost (the deepest cause) first, the thrown error last (Sentry order).
    const exception = chain
      .reverse()
      .map((e, i, a) => exceptionOf(e, i === a.length - 1 ? mechanism : "chained", handled));
    const lv = props?.level;
    const level = typeof lv === "string" ? (lv as KetCrash["level"]) : handled ? "error" : "fatal";
    const c = build(ts, level, handled, exception, undefined, props);
    if (c) send(c);
  };

  // ---- breadcrumbs --------------------------------------------------------------------
  offs.push(
    api.onEvent((e) => {
      if (e.event === "$pageview")
        crumb({
          ts: e.ts,
          type: "navigation",
          category: "pageview",
          data: { to: String(e.properties?.$current_url ?? "") },
        });
      else if (e.event !== "$heatmap" && e.event !== "$flag_exposure")
        crumb({ ts: e.ts, type: "event", category: "ket", message: e.event });
    }),
  );
  const on = <K extends keyof WindowEventMap>(
    t: K,
    f: (e: WindowEventMap[K]) => void,
    target: Window | Document = window,
    capt = false,
  ) => {
    target.addEventListener(t, f as EventListener, capt);
    offs.push(() => target.removeEventListener(t, f as EventListener, capt));
  };
  /** Replaces `obj[name]` by `wrap(original)`; teardown restores it only if it is still ours. */
  const patch = <T extends object, K extends keyof T>(obj: T, name: K, wrap: (f: T[K]) => T[K]) => {
    const orig = obj[name];
    if (typeof orig !== "function") return;
    const w = wrap(orig);
    obj[name] = w;
    offs.push(() => {
      if (obj[name] === w) obj[name] = orig;
    });
  };

  if (typeof window !== "undefined" && opts.breadcrumbs !== false) {
    on(
      "click",
      (e) => {
        const t = e.target as Element | null;
        if (t?.nodeType !== 1 || t.closest("[data-ket-no-capture], .ket-no-capture")) return;
        crumb({ ts: api.now(), type: "click", category: "ui.click", message: describe(t) });
      },
      document,
      true,
    );
    let from = cleanUrl(location.href);
    const navd = () => {
      const to = cleanUrl(location.href);
      if (to !== from) crumb({ ts: api.now(), type: "navigation", data: { from, to } });
      from = to;
    };
    on("popstate", navd);
    on("hashchange", navd);
    for (const level of ["debug", "info", "log", "warn", "error"] as const)
      patch(
        console,
        level,
        (f) =>
          // biome-ignore lint/suspicious/noExplicitAny: console's own signature
          function (this: Console, ...args: any[]) {
            if (!inside) {
              inside = true;
              try {
                const msg = args
                  .map((a) => str(a))
                  .join(" ")
                  .slice(0, 500);
                crumb({
                  ts: api.now(),
                  type: "console",
                  category: "console",
                  level: level === "warn" ? "warning" : level === "log" ? "info" : level,
                  message: msg,
                });
                if (level === "error" && opts.consoleErrors) {
                  const err = args.find((a) => a instanceof Error);
                  if (err) capture(err, undefined, api.now(), "console", true);
                  else {
                    const c = build(api.now(), "error", true, undefined, msg);
                    if (c) send(c);
                  }
                }
              } finally {
                inside = false;
              }
            }
            return (f as (...a: unknown[]) => unknown).apply(this, args);
          } as never,
      );
    const http = (method: string, url: string, status: number, t0: number) => {
      if (url.startsWith(host)) return; // Ket's own requests
      crumb({
        ts: t0,
        type: "http",
        category: "fetch",
        level: status === 0 || status >= 500 ? "error" : status >= 400 ? "warning" : "info",
        message: `${method} ${pathOf(url)} ${status || "failed"}`,
        data: { method, status, duration_ms: api.now() - t0 },
      });
    };
    patch(
      globalThis,
      "fetch",
      (f) =>
        async function (this: unknown, input: RequestInfo | URL, init?: RequestInit) {
          const t0 = api.now();
          const url = input instanceof Request ? input.url : String(input);
          const method = (
            init?.method ?? (input instanceof Request ? input.method : "GET")
          ).toUpperCase();
          try {
            const res = await (f as typeof fetch).call(this, input, init);
            http(method, url, res.status, t0);
            return res;
          } catch (e) {
            http(method, url, 0, t0);
            throw e;
          }
        } as never,
    );
    if (typeof XMLHttpRequest !== "undefined") {
      const meta = new WeakMap<XMLHttpRequest, [string, string]>();
      patch(
        XMLHttpRequest.prototype,
        "open",
        (f) =>
          function (this: XMLHttpRequest, method: string, url: string | URL, ...rest: unknown[]) {
            meta.set(this, [String(method).toUpperCase(), String(url)]);
            return (f as (...a: unknown[]) => void).call(this, method, url, ...rest);
          } as never,
      );
      patch(
        XMLHttpRequest.prototype,
        "send",
        (f) =>
          function (this: XMLHttpRequest, ...a: unknown[]) {
            const m = meta.get(this);
            const t0 = api.now();
            if (m) this.addEventListener("loadend", () => http(m[0], m[1], this.status, t0));
            return (f as (...x: unknown[]) => void).apply(this, a);
          } as never,
      );
    }
    const RO = (
      globalThis as {
        ReportingObserver?: new (
          cb: (r: { type: string; body?: Props }[]) => void,
          o?: object,
        ) => { observe(): void; disconnect(): void };
      }
    ).ReportingObserver;
    if (RO) {
      try {
        const ro = new RO(
          (reports) => {
            for (const r of reports)
              crumb({
                ts: api.now(),
                type: "log",
                category: `report.${r.type}`,
                level: "warning",
                message: str(r.body?.message ?? r.body?.blockedURL ?? r.type),
              });
          },
          { types: ["deprecation", "intervention", "csp-violation"], buffered: true },
        );
        ro.observe();
        offs.push(() => ro.disconnect());
      } catch {
        // Unsupported report types: no reports.
      }
    }
  }

  if (typeof window !== "undefined" && opts.globalHandlers !== false) {
    on("error", (e) => {
      if (e.error !== undefined && e.error !== null)
        capture(e.error, undefined, api.now(), "onerror", false);
      else {
        // A cross-origin script ("Script error.") or a bare message: a frame from the event.
        const ex = exceptionOf(e.message || "Unknown error", "onerror", false);
        const c = build(
          api.now(),
          "fatal",
          false,
          [
            {
              ...ex,
              ...(e.filename
                ? {
                    stacktrace: {
                      frames: [
                        {
                          abs_path: e.filename,
                          lineno: e.lineno,
                          colno: e.colno,
                          in_app: e.filename.startsWith(location.origin),
                        },
                      ],
                    },
                  }
                : {}),
            },
          ],
          undefined,
        );
        if (c) send(c);
      }
    });
    on("unhandledrejection", (e) =>
      capture(e.reason, undefined, api.now(), "onunhandledrejection", false),
    );
  }

  // Crashes a previous load could not send.
  try {
    const old = JSON.parse(ls.get(qKey) ?? "[]");
    if (Array.isArray(old) && old.length) {
      queue = old.filter(isObj).slice(-MAX_QUEUE) as unknown as KetCrash[];
      void pump();
    }
  } catch {
    ls.set(qKey, null);
  }
  offs.push(api.onHide(() => void pump(true)));

  return {
    capture: (e, p, ts) => capture(e, p, ts),
    message(msg, level, ts) {
      const c = build(ts, level ?? "info", true, undefined, String(msg));
      if (c) send(c);
    },
    crumb,
    off() {
      clearTimeout(retryT);
      for (const f of offs.splice(0)) f();
    },
  };
}
