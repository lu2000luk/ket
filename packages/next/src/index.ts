// @ket/next, server side (02 §14.1 "Next.js", 05 §6.5): flags bootstrap for RSC and route handlers,
// middleware evaluation with local rules, a route-handler wrapper and `onRequestError`. It takes a
// server client (`@ket/js/node` or `@ket/js/edge`) and plain Web `Request`s, so nothing here imports
// `next`: it works with every Next version that has the App Router and with fake requests in tests.
import {
  crashRequest,
  type EvalContext,
  type EvaluationDetails,
  type FlagValue,
  type KetBootstrap,
  type KetServer,
  type RequestScope,
} from "@ket/js/edge";

export type { KetBootstrap } from "@ket/js/edge";

/** The anonymous id cookie the middleware sets and the bootstrap reads. */
export const ANON_COOKIE = "ket_aid";
const YEAR_S = 365 * 86_400;

/** `cookies()` of `next/headers`, a `NextRequest.cookies`, or anything with `get(name)?.value`. */
export interface CookieReader {
  get(name: string): { value: string } | undefined;
}

export interface UserInput {
  appId?: string;
  props?: Record<string, unknown>;
}

export interface BootstrapOptions {
  /** `await cookies()`: the anonymous id is read from `cookieName`. */
  cookies?: CookieReader;
  /** The signed-in user, if any. */
  user?: UserInput;
  /** More context (groups, device, app, ctx); `user` and the cookie fill `context.user`. */
  context?: EvalContext;
  /** Only these flags (default: every client-visible flag). */
  keys?: string[];
  cookieName?: string;
}

const contextOf = (
  anon: string | undefined,
  user?: UserInput,
  base?: EvalContext,
): EvalContext => ({
  ...base,
  user: {
    ...base?.user,
    ...(user?.appId ? { appId: user.appId } : {}),
    ...(user?.props ? { props: { ...base?.user?.props, ...user.props } } : {}),
    ...(anon ? { anonymousId: anon } : {}),
  },
});

/**
 * The `KetBootstrap` blob for `<KetNextProvider bootstrap>` (05 §6.5), from a Server Component, a
 * route handler or a server action: `getBootstrap(ket, { cookies: await cookies(), user })`.
 * Exposures are not logged here; the browser logs them on first read.
 */
export function getBootstrap(ket: KetServer, o: BootstrapOptions = {}): Promise<KetBootstrap> {
  const anon = o.cookies?.get(o.cookieName ?? ANON_COOKIE)?.value;
  return ket.flags.bootstrap(
    contextOf(anon, o.user, o.context),
    o.keys ? { keys: o.keys } : undefined,
  );
}

const cookieOf = (req: Request, name: string): string | undefined => {
  for (const part of (req.headers.get("cookie") ?? "").split(";")) {
    const i = part.indexOf("=");
    if (i > 0 && part.slice(0, i).trim() === name)
      try {
        return decodeURIComponent(part.slice(i + 1).trim());
      } catch {
        return undefined; // malformed: treated as no cookie, so a fresh one replaces it
      }
  }
  return undefined;
};

const ANON = /^[A-Za-z0-9_.:-]{1,200}$/;
const newAnon = () => {
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  return `anon_${Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("")}`;
};

export interface MiddlewareFlagsOptions {
  /** The flags to evaluate (local rules; a server-locality flag waits up to 50 ms). */
  keys: string[];
  user?: (req: Request) => UserInput | undefined;
  context?: (req: Request) => EvalContext | undefined;
  cookieName?: string;
}

export interface MiddlewareFlags {
  /** The cookie's anonymous id, or a new one (then `setCookie` is set). */
  anonymousId: string;
  context: EvalContext;
  flags: Record<string, EvaluationDetails<FlagValue>>;
  /** A `Set-Cookie` value for a new anonymous id, else null. */
  setCookie: string | null;
}

/**
 * Evaluates `keys` for a middleware request with the local rules (05 §6.3): for rewrites, redirects
 * and A/B routing at the edge. Reads are exposures. A first visit gets a new anonymous id: put
 * `setCookie` on the response (`withKetCookie`) and forward it to the render (`ketRequestHeaders`),
 * so the page's bootstrap evaluates the same unit.
 */
export async function evaluateFlags(
  ket: KetServer,
  req: Request,
  o: MiddlewareFlagsOptions,
): Promise<MiddlewareFlags> {
  const name = o.cookieName ?? ANON_COOKIE;
  const had = cookieOf(req, name);
  const anonymousId = had && ANON.test(had) ? had : newAnon();
  const context = contextOf(anonymousId, o.user?.(req), o.context?.(req));
  await ket.flags.ready();
  const flags: Record<string, EvaluationDetails<FlagValue>> = {};
  await Promise.all(
    o.keys.map(async (k) => {
      flags[k] = await ket.flags.evaluateAsync(context, k, null);
    }),
  );
  const secure = new URL(req.url).protocol === "https:" ? "; Secure" : "";
  return {
    anonymousId,
    context,
    flags,
    setCookie:
      anonymousId === had
        ? null
        : `${name}=${anonymousId}; Path=/; Max-Age=${YEAR_S}; SameSite=Lax${secure}`,
  };
}

/** Adds the new anonymous id cookie (if any) to a response (`NextResponse.next()`, a rewrite, …). */
export function withKetCookie<R extends Response>(res: R, r: MiddlewareFlags): R {
  if (r.setCookie) res.headers.append("set-cookie", r.setCookie);
  return res;
}

/**
 * The request headers with the anonymous id cookie added, for
 * `NextResponse.next({ request: { headers: ketRequestHeaders(req, r) } })`: the render of this very
 * request then sees the cookie the browser gets with the response.
 */
export function ketRequestHeaders(
  req: Request,
  r: MiddlewareFlags,
  cookieName = ANON_COOKIE,
): Headers {
  const h = new Headers(req.headers);
  if (r.setCookie) {
    const c = h.get("cookie");
    h.set("cookie", `${c ? `${c}; ` : ""}${cookieName}=${r.anonymousId}`);
  }
  return h;
}

export interface RouteOptions {
  /** `after` from `next/server` (or a platform `waitUntil`): flush after the response instead of before. */
  waitUntil?: (p: Promise<unknown>) => void;
  /** Scope fields for the request (the user's ids, from the session). */
  identify?: (req: Request) => RequestScope | undefined;
}

/**
 * Wraps an App Router route handler: events and crashes inside it carry the request's IP, user agent
 * and path (`ket.withRequest`), a thrown error is captured (`mechanism: next.route_handler`) and
 * rethrown, and the queues flush before the response returns (or through `waitUntil`).
 */
export function withKet<A extends unknown[]>(
  ket: KetServer,
  handler: (req: Request, ...rest: A) => Response | Promise<Response>,
  o: RouteOptions = {},
): (req: Request, ...rest: A) => Promise<Response> {
  return (req, ...rest) =>
    ket.withRequest(
      req,
      async () => {
        try {
          return await handler(req, ...rest);
        } catch (e) {
          // explicit: runtimes without AsyncLocalStorage lose the scope across awaits
          ket.captureException(e, {
            handled: false,
            mechanism: "next.route_handler",
            request: crashRequest(req),
          });
          throw e;
        } finally {
          if (o.waitUntil) o.waitUntil(ket.flush());
          else await ket.flush();
        }
      },
      { ...(o.waitUntil ? { waitUntil: o.waitUntil } : {}), ...o.identify?.(req) },
    );
}

/** What Next passes to `onRequestError` in `instrumentation.ts` (Next 15+). */
export interface NextRequestInfo {
  path: string;
  method: string;
  headers: Record<string, string | string[] | undefined>;
}
export interface NextErrorContext {
  routerKind?: string;
  routePath?: string;
  routeType?: string;
  renderSource?: string;
  revalidateReason?: string;
}

/**
 * `export const onRequestError = ketOnRequestError(ket)` in `instrumentation.ts`: every server error
 * Next reports (Server Components, route handlers, server actions, middleware) becomes a crash with
 * the route as tags, sent before Next goes on.
 */
export function ketOnRequestError(ket: KetServer) {
  return async (err: unknown, request: NextRequestInfo, context: NextErrorContext = {}) => {
    const ua = request.headers["user-agent"];
    const tags: Record<string, string> = {};
    for (const [k, v] of Object.entries(context)) if (typeof v === "string") tags[`next.${k}`] = v;
    ket.captureException(err, {
      handled: false,
      mechanism: "next.on_request_error",
      tags,
      request: {
        method: request.method,
        url: request.path.split("?")[0],
        ...(ua ? { headers: { "user-agent": Array.isArray(ua) ? ua[0] : ua } } : {}),
      },
    });
    await ket.flush();
  };
}
