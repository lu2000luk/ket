// What a backend forwards about the end user behind a request: `$ip` (honoured for `ket_sk_` keys
// only, 02 §3.4) and the user agent, read from a Fetch `Request`, a Node `IncomingMessage`, or a
// framework request that carries `headers` (Express, Fastify, Koa).

/** A Fetch `Request`, or any object with Node-style `headers` (and `socket` / `ip`). */
export type AnyRequest =
  | { headers: { get(name: string): string | null }; method?: string; url?: string }
  | {
      headers: Record<string, string | string[] | undefined>;
      method?: string;
      url?: string;
      originalUrl?: string;
      ip?: string;
      socket?: { remoteAddress?: string };
    };

export interface RequestMeta {
  ip?: string;
  userAgent?: string;
  request: { method?: string; url?: string };
}

export interface RequestMetaOptions {
  /**
   * Read the client IP from `cf-connecting-ip`, `fly-client-ip`, `x-real-ip` or `x-forwarded-for`
   * (the rightmost public entry: proxies append, so the left is client-chosen) before the socket address. Default true: most apps sit behind a proxy. Set false
   * when the app faces the internet directly, since a client can send any of these headers.
   */
  trustProxy?: boolean;
}

export const header = (r: AnyRequest, name: string): string | undefined => {
  const h = r.headers as { get?: unknown };
  if (typeof h.get === "function")
    return (h.get as (n: string) => string | null)(name) ?? undefined;
  const v = (r.headers as Record<string, string | string[] | undefined>)[name];
  return Array.isArray(v) ? v[0] : v;
};

// Single-value headers a proxy sets (and overwrites) first; `x-forwarded-for` is client-extendable.
const PROXY = ["cf-connecting-ip", "fly-client-ip", "x-real-ip"];
const PRIVATE =
  /^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|::1$|f[cd][0-9a-f]{2}:|fe80:|::ffff:(10|127|192\.168)\.)/i;

/** The rightmost non-private `x-forwarded-for` entry (the one our own proxies saw), else the first. */
const forwardedFor = (v: string | undefined): string | undefined => {
  const all = (v ?? "")
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);
  return [...all].reverse().find((x) => !PRIVATE.test(x)) ?? all[0];
};

/** The end user's IP, user agent, method and URL (without the query, which can carry tokens). */
export function requestMeta(r: AnyRequest, o: RequestMetaOptions = {}): RequestMeta {
  let ip: string | undefined;
  if (o.trustProxy !== false) {
    for (const h of PROXY) {
      const v = header(r, h)?.split(",")[0]?.trim();
      if (v) {
        ip = v;
        break;
      }
    }
    ip ??= forwardedFor(header(r, "x-forwarded-for"));
  }
  const n = r as { ip?: string; socket?: { remoteAddress?: string } };
  ip ??= n.socket?.remoteAddress ?? (typeof n.ip === "string" ? n.ip : undefined);
  const raw = (r as { originalUrl?: string }).originalUrl ?? r.url;
  return {
    ...(ip ? { ip: ip.replace(/^::ffff:/, "") } : {}),
    ...(header(r, "user-agent") ? { userAgent: header(r, "user-agent") } : {}),
    request: {
      ...(r.method ? { method: r.method } : {}),
      ...(raw ? { url: raw.split("?")[0] } : {}),
    },
  };
}

/** A crash's `request` for `r` (06 §2.2.2): method, URL without the query, user agent. */
export function crashRequest(r: AnyRequest): {
  method?: string;
  url?: string;
  headers?: Record<string, string>;
} {
  const m = requestMeta(r, { trustProxy: false });
  return { ...m.request, ...(m.userAgent ? { headers: { "user-agent": m.userAgent } } : {}) };
}
