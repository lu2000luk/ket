// `@ket/js/edge` (Workers, Vercel Edge, Deno, Bun): Web APIs only, deflate-raw (codec 1) through
// CompressionStream. Flags default to stale-while-revalidate without a stream (05 §6.5: isolates are
// short-lived); request scopes use `AsyncLocalStorage` where the runtime exposes it globally.
import {
  crashRequest,
  createServerClient,
  type KetServer,
  type RequestScope,
  type ScopeStore,
  type ServerOptions,
} from "./server.ts";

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
