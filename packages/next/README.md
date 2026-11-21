# @ket/next

Ket for Next.js (App Router; 02 §14.1 "Next.js", 05 §6.5). The server helpers take a server client (`@ket/js/node`, or `@ket/js/edge` in the edge runtime) and plain Web `Request`s, so the package imports nothing from `next`; it peer-depends on `next >= 15` and `react >= 18.2`.

```ts
// lib/ket.ts
import { init } from "@ket/js/node";
export const ket = init("ket_sk_…", { host: "https://ket.example.com" });

// middleware.ts: A/B routing with the local rules, and the anonymous id cookie
import { NextResponse, type NextRequest } from "next/server";
import { evaluateFlags, ketRequestHeaders, withKetCookie } from "@ket/next";
export async function middleware(req: NextRequest) {
  const r = await evaluateFlags(ket, req, { keys: ["new-checkout"] });
  const request = { headers: ketRequestHeaders(req, r) };
  const res = r.flags["new-checkout"].value
    ? NextResponse.rewrite(new URL("/checkout-v2", req.url), { request })
    : NextResponse.next({ request });
  return withKetCookie(res, r);
}

// app/layout.tsx (a Server Component)
import { cookies } from "next/headers";
import { getBootstrap } from "@ket/next";
import { KetNextProvider } from "@ket/next/client";
export default async function Layout({ children }) {
  const bootstrap = await getBootstrap(ket, { cookies: await cookies(), user: { appId: session?.userId } });
  return (
    <html><body>
      <KetNextProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com" }} bootstrap={bootstrap}>
        {children}
      </KetNextProvider>
    </body></html>
  );
}

// app/api/orders/route.ts
import { after } from "next/server";
import { withKet } from "@ket/next";
export const POST = withKet(ket, async (req) => {
  ket.capture({ event: "order_paid", userId: "u_42" });
  return Response.json({ ok: true });
}, { waitUntil: after });

// instrumentation.ts
import { ketOnRequestError } from "@ket/next";
export const onRequestError = ketOnRequestError(ket);
```

- `getBootstrap(ket, { cookies, user, context, keys, cookieName })`: `ket.flags.bootstrap()` for the cookie's anonymous id and the user (local evaluation; the browser logs the exposures on first read). Pass the blob to `<KetNextProvider bootstrap>`.
- `evaluateFlags(ket, req, { keys, user, context, cookieName })`: waits for the rules (`flags.ready()`, at most `initTimeoutMs`), then evaluates each key (`evaluateAsync`: local, or at most 50 ms for a server-locality flag; reads are exposures). Returns `{ anonymousId, context, flags, setCookie }`. The anonymous id is the `ket_aid` cookie, or a new `anon_…` (then `setCookie` is a one-year `SameSite=Lax` cookie, `Secure` on https). `withKetCookie(res, r)` puts it on the response; `ketRequestHeaders(req, r)` forwards it to this request's render, so the page's bootstrap evaluates the same unit and the browser adopts the id.
- `withKet(ket, handler, { waitUntil, identify })`: the request becomes the scope (`ket.withRequest`: IP, user agent, path; `identify(req)` adds the user's ids), a thrown error is captured (`mechanism: next.route_handler`, unhandled) and rethrown, and the queues flush before the response returns, or through `waitUntil` (`after` from `next/server`).
- `ketOnRequestError(ket)`: Next's `onRequestError` hook (Server Components, route handlers, server actions, middleware): a crash with `next.routerKind`, `next.routePath`, `next.routeType` and `next.renderSource` tags and the request's method, path and user agent, flushed before Next goes on.
- `@ket/next/client` (`"use client"`): `<KetNextProvider apiKey options bootstrap>` is `<KetProvider>` with `options.bootstrap` set to the blob, so the server render and hydration read the same values (no mismatch); it re-exports `@ket/react` (`useFlag`, `<KetFeature>`, `<KetErrorBoundary>`, …).

The AI server helper is the server client's `ket.ai.headers()` (see `@ket/js`); an OpenAI/Anthropic client config helper waits for the AI proxy.
