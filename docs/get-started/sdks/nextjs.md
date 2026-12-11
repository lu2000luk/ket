# Next.js (`@ket/next`)

Ket for the Next.js App Router (Next 15 or later): flags evaluated on the server so the first render already has
them, A/B routing in middleware, crash reports from route handlers and Server Components, and the React hooks of
[`@ket/react`](react.md) on the client.

```sh
npm i @ket/js @ket/react @ket/next
```

## A server client

```ts
// lib/ket.ts
import { init } from "@ket/js/node";

export const ket = init("ket_sk_…", { host: "https://ket.example.com" });
```

## Flags in the first render

`getBootstrap` evaluates the flags on the server for the visitor's anonymous id cookie and the signed-in user;
`KetNextProvider` hands them to the browser, so server render and hydration show the same values and nothing
flickers.

```tsx
// app/layout.tsx
import { init } from "@ket/js/node";
import { getBootstrap } from "@ket/next";
import { KetNextProvider } from "@ket/next/client";
import { cookies } from "next/headers";
import type { ReactNode } from "react";

const ket = init("ket_sk_…", { host: "https://ket.example.com" }); // or import it from lib/ket.ts

export default async function Layout({ children }: { children: ReactNode }) {
  const bootstrap = await getBootstrap(ket, { cookies: await cookies() });
  return (
    <html lang="en">
      <body>
        <KetNextProvider apiKey="ket_pk_…" options={{ host: "https://ket.example.com" }} bootstrap={bootstrap}>
          {children}
        </KetNextProvider>
      </body>
    </html>
  );
}
```

Pass `user: { appId }` to `getBootstrap` once the visitor is signed in. Client components then read flags with
`useFlag` from `@ket/next/client`.

## A/B routing in middleware

`evaluateFlags` evaluates flags for the request, sets the anonymous id cookie on a first visit and forwards it to
the render, so the page and the browser see the same variant:

```ts
// middleware.ts
import { init } from "@ket/js/node";
import { evaluateFlags, ketRequestHeaders, withKetCookie } from "@ket/next";
import { NextResponse } from "next/server";

const ket = init("ket_sk_…", { host: "https://ket.example.com" }); // or import it from lib/ket.ts

export async function middleware(req: Request) {
  const r = await evaluateFlags(ket, req, { keys: ["new-checkout"] });
  const request = { headers: ketRequestHeaders(req, r) };
  const res = r.flags["new-checkout"].value
    ? NextResponse.rewrite(new URL("/checkout-v2", req.url), { request })
    : NextResponse.next({ request });
  return withKetCookie(res, r);
}
```

## Route handlers and errors

- `withKet(ket, handler, { waitUntil: after })` makes the request the scope of every event and crash inside the
  handler and flushes before the response is done.
- `export const onRequestError = ketOnRequestError(ket)` in `instrumentation.ts` reports errors of Server
  Components, route handlers, server actions and middleware with the route and request.

More in the [package README](../../../packages/next/README.md).
