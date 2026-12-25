// The mocked API of the screenshot and layout-shift harnesses: @ket/api's mock server answering /api/v1 in the browser.
import { createMockServer, type MockHandlers } from "@ket/api/mock";
import type { Page } from "@playwright/test";
import { ME, type Shot } from "./shots.manifest";

/** The Ops whose missing fixture the page shows as an error; one that it goes on without (a fallback) is fine. */
export const unmocked = (page: Page) =>
  page.evaluate(() => document.body.textContent?.match(/no mock handler for [\w.]+/g) ?? []);

/** `delay` (ms per request path) holds each answer back, so a page shows its loading state first (shift.spec.ts). */
export async function mock(page: Page, shot: Shot, delay?: (path: string) => number) {
  const server = createMockServer((shot.ops ?? {}) as MockHandlers);
  const json = (status: number, body: unknown) => ({
    status,
    contentType: "application/json",
    body: JSON.stringify(body),
  });
  await page.route("**/api/v1/**", async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    if (delay) await new Promise((r) => setTimeout(r, delay(url.pathname)));
    if (url.pathname === "/api/v1/instance")
      return route.fulfill(
        json(200, {
          version: "1.0.0",
          auth_methods: ["password"],
          setup_required: false,
          source_url: "https://example.com/ket",
          ...shot.instance,
        }),
      );
    if (url.pathname === "/api/v1/me")
      return route.fulfill(
        shot.me === null
          ? json(401, { error: { code: "unauthenticated", message: "Sign in" } })
          : json(200, shot.me ?? ME),
      );
    const sse = Object.entries(shot.sse ?? {}).find(([suffix]) => url.pathname.endsWith(suffix));
    if (sse) return route.fulfill({ status: 200, contentType: "text/event-stream", body: sse[1] });
    const fixed = shot.requests?.[`${req.method()} ${url.pathname.replace(/^\/api\/v1/, "")}`];
    if (fixed !== undefined) return route.fulfill(json(200, fixed));
    const res = await server.fetch(url.toString(), {
      method: req.method(),
      headers: req.headers(),
      body: req.method() === "GET" || req.method() === "HEAD" ? undefined : req.postData(),
    });
    return route.fulfill({
      status: res.status,
      headers: Object.fromEntries(res.headers),
      body: Buffer.from(await res.arrayBuffer()),
    });
  });
}
