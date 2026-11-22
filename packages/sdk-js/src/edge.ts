// `@ket/js/edge` (Workers, Vercel Edge, Deno, Bun): Web APIs only, deflate-raw (codec 1) through
// CompressionStream. Flags default to stale-while-revalidate without a stream (05 §6.5: isolates are
// short-lived); request scopes use `AsyncLocalStorage` where the runtime exposes it globally.
import {
  crashRequest,
  createServerClient,
  type KetServer,
  type RequestScope,
  type RulesCache,
  type ScopeStore,
  type ServerOptions,
} from "./server.ts";
import { hash, isObj } from "./util.ts";

export type * from "./server.ts";
export { crashRequest, LIB_VERSION, requestMeta } from "./server.ts";
export { mintUserToken } from "./token.ts";

type Als = new () => ScopeStore;

/** A Workers / Deno `fetch` handler's execution context. */
export interface WaitUntilContext {
  waitUntil(p: Promise<unknown>): void;
}

export const init = (key: `ket_sk_${string}`, o: ServerOptions): KetServer => {
  const A = (globalThis as { AsyncLocalStorage?: Als }).AsyncLocalStorage;
  return createServerClient(
    key,
    { ...o, flags: o.flags === false ? false : { stream: false, ...o.flags } },
    { lib: "ket-edge", lazy: true, ...(A ? { scope: new A() } : {}) },
  );
};

/**
 * Wraps a `fetch(request, env, ctx)` handler: the request becomes the scope (IP, user agent, path,
 * `ctx.waitUntil`), a thrown error is captured (`mechanism: edge.fetch`) and rethrown, and the
 * queues flush through `ctx.waitUntil` (awaited when there is no ctx).
 */
export function wrapFetch<Env, Ctx extends WaitUntilContext | undefined>(
  ket: KetServer,
  handler: (req: Request, env: Env, ctx: Ctx) => Response | Promise<Response>,
  scope?: (req: Request, env: Env) => RequestScope | undefined,
): (req: Request, env: Env, ctx: Ctx) => Promise<Response> {
  return (req, env, ctx) => {
    const waitUntil = ctx ? (p: Promise<unknown>) => ctx.waitUntil(p) : undefined;
    return ket.withRequest(
      req,
      async () => {
        try {
          return await handler(req, env, ctx);
        } catch (e) {
          // explicit: runtimes without AsyncLocalStorage lose the scope across awaits
          ket.captureException(e, {
            handled: false,
            mechanism: "edge.fetch",
            request: crashRequest(req),
          });
          throw e;
        } finally {
          if (waitUntil) waitUntil(ket.flush());
          else await ket.flush();
        }
      },
      { ...(waitUntil ? { waitUntil } : {}), ...scope?.(req, env) },
    );
  };
}

/** The cache entry name the edge client reads its rules from (`flags.cache`) for secret key `key`. */
export const rulesCacheKey = (key: string): string => `ket:flags:rules:${hash(key)}`;

// the rules payload is capped at 256 KiB (larger ones are left out), so 1 MiB leaves room for the envelope
const MAX_WEBHOOK_BYTES = 1 << 20;

/** Options of `handleRulesWebhook`. */
export interface RulesWebhookOptions {
  /** The webhook endpoint's `whsec_…` signing secret. */
  secret: string;
  /** The `ket_sk_…` key the edge client is initialized with: it names the cache entry. */
  key: `ket_sk_${string}`;
  /** The cache the edge client gets as `flags.cache` (a Workers KV namespace fits). */
  cache: RulesCache;
  /** Accepted clock skew of `webhook-timestamp`, in seconds; default 300. */
  toleranceSec?: number;
}

/**
 * Receives Ket's rules webhook (05 §6.5, event `flags.rules_changed`) and stores the rules where
 * `init(key, { flags: { cache } })` reads them, so isolates start from the pushed rules. Verifies
 * the Standard Webhooks signature (`webhook-id`, `webhook-timestamp`, `webhook-signature`); answers
 * 401 when it does not match or is stale, 413 for a declared body over 1 MiB, 400 for a body that is not JSON, 202 when the payload
 * was left out (over 256 KiB: clients fetch `/f/v1/rules` themselves) or is older than the
 * stored one, 204 when stored, and 204 for any other event type (ignored).
 */
export async function handleRulesWebhook(req: Request, o: RulesWebhookOptions): Promise<Response> {
  if (req.method !== "POST") return new Response(null, { status: 405 });
  const id = req.headers.get("webhook-id");
  const ts = req.headers.get("webhook-timestamp");
  const sig = req.headers.get("webhook-signature");
  if (!id || !ts || !sig) return new Response(null, { status: 401 });
  // the body is read before the signature can be checked: refuse a declared size over the cap first
  // shortcut: a chunked body without content-length is still read whole (Workers cap it), stream-count if needed
  if (Number(req.headers.get("content-length") ?? 0) > MAX_WEBHOOK_BYTES)
    return new Response(null, { status: 413 });
  const body = await req.text();
  if (!(await verify(o.secret, id, ts, body, sig, o.toleranceSec ?? 300)))
    return new Response(null, { status: 401 });
  let j: unknown;
  try {
    j = JSON.parse(body);
  } catch {
    return new Response(null, { status: 400 });
  }
  if (!isObj(j)) return new Response(null, { status: 400 });
  if (j.type !== "flags.rules_changed") return new Response(null, { status: 204 });
  const obj = isObj(j.data) ? j.data.object : null;
  if (!isObj(obj) || !isObj(obj.payload)) return new Response(null, { status: 202 });
  const k = rulesCacheKey(o.key);
  // a retried older delivery never replaces newer rules
  const cur = await Promise.resolve(o.cache.get(k)).catch(() => null);
  const curVersion = cur ? versionOf(cur) : null;
  const version = obj.payload.version;
  if (typeof version === "number" && curVersion !== null && curVersion >= version)
    return new Response(null, { status: 202 });
  const etag = typeof obj.etag === "string" ? obj.etag : null;
  await o.cache.put(k, JSON.stringify({ at: Date.now(), etag, payload: obj.payload }), {
    expirationTtl: 86_400,
  });
  return new Response(null, { status: 204 });
}

const versionOf = (stored: string): number | null => {
  try {
    const v = (JSON.parse(stored) as { payload?: { version?: unknown } }).payload?.version;
    return typeof v === "number" ? v : null;
  } catch {
    return null;
  }
};

const b64 = (s: string): Uint8Array<ArrayBuffer> | null => {
  try {
    return Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
};

async function verify(
  secret: string,
  id: string,
  ts: string,
  body: string,
  header: string,
  toleranceSec: number,
): Promise<boolean> {
  const t = Number(ts);
  if (!Number.isFinite(t) || Math.abs(Date.now() / 1000 - t) > toleranceSec) return false;
  const raw = b64(secret.replace(/^whsec_/, ""));
  if (!raw) return false;
  const key = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, [
    "verify",
  ]);
  const data = new TextEncoder().encode(`${id}.${ts}.${body}`);
  // the header may carry several space-separated signatures (secret rotation)
  for (const part of header.split(" ")) {
    const [v, s] = part.split(",", 2);
    const mac = v === "v1" && s ? b64(s) : null;
    // subtle.verify compares in constant time
    if (mac && (await crypto.subtle.verify("HMAC", key, mac, data))) return true;
  }
  return false;
}
