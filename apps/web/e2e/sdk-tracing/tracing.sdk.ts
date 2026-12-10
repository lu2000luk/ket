// Zero-config browser tracing on the fixture page of serve.mjs (21 §6.2, §6.5, roadmap #407): page load (with
// Navigation Timing children and resources), fetch, XHR, SPA route and web vital spans reach the mock OTLP receiver
// with the 21 §6.1 resource; traceparent goes to the page's own origin and Ket's host only, never to a third-party
// origin or Ket's ingest; a flag call inside a span carries that span's trace; nothing is recorded without consent.
import { expect, type Page, test } from "@playwright/test";

type Span = { name: string; traceId: string; spanId: string; parentSpanId?: string; kind: number };
type Received = {
  spans: Span[];
  resources: { attributes: { key: string; value: Record<string, unknown> }[] }[];
};

const ket = (page: Page) => {
  const base = new URL(page.url() || "http://localhost");
  return `http://127.0.0.1:${base.port}`;
};
const received = async (page: Page, origin: string): Promise<Received> =>
  (await page.request.get(`${origin}/__spans`)).json();
const seen = async (page: Page, origin: string): Promise<Record<string, string | null>> =>
  (await page.request.get(`${origin}/__seen`)).json();

const click = async (page: Page, id: string, text: RegExp) => {
  await page.click(`#${id}`);
  await expect(page.locator("#out")).toHaveText(text);
};

test("page load, fetch, XHR, routes and vitals reach the receiver; traceparent on allowed origins only", async ({
  page,
}) => {
  await page.goto("/?consent=granted");
  const k = ket(page);
  await page.request.get(`${k}/__reset`);
  await page.reload();
  // the chunk starts after the bootstrap; wait until it records
  await page.waitForFunction(() =>
    (window as unknown as { tracing: { recording(): boolean } }).tracing.recording(),
  );
  await page.waitForTimeout(300);

  await click(page, "fetch", /ok \/api\/data/);
  await click(page, "xhr", /ok \/api\/xhr/);
  await click(page, "other", /third/);
  await click(page, "flag", /version/);
  await click(page, "route", /ok \/api\/cart/);

  // page hide flushes the queue (keepalive)
  await page.goto("about:blank");
  await expect
    .poll(async () => (await received(page, k)).spans.map((s) => s.name), { timeout: 10_000 })
    .toEqual(expect.arrayContaining(["documentLoad", "HTTP GET", "navigation", "web_vital.TTFB"]));

  const { spans, resources } = await received(page, k);
  const names = spans.map((s) => s.name);
  for (const n of ["dns", "request", "response", "dom_interactive", "load", "resource"])
    expect(names, n).toContain(n);
  expect(names.some((n) => /^web_vital\.(FCP|LCP|CLS)$/.test(n))).toBe(true);
  const doc = spans.find((s) => s.name === "documentLoad") as Span;
  expect(spans.find((s) => s.name === "load")?.parentSpanId).toBe(doc.spanId);
  // the route's request is a child of its navigation span
  const nav = spans.find((s) => s.name === "navigation") as Span;
  expect(spans.some((s) => s.name === "HTTP GET" && s.parentSpanId === nav.spanId)).toBe(true);

  const attrs = Object.fromEntries(
    resources[0].attributes.map((a) => [a.key, Object.values(a.value)[0]]),
  );
  expect(attrs["service.name"]).toBe("shop");
  expect(attrs["ket.source"]).toBe("sdk:web");
  expect(attrs["telemetry.sdk.name"]).toBe("@ket/js");
  expect(String(attrs["session.id"])).toMatch(/^[0-9a-f-]{36}$/);

  const s = await seen(page, k);
  const tp = /^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/;
  expect(s["/api/data"]).toMatch(tp);
  expect(s["/api/xhr"]).toMatch(tp);
  expect(s["/third"]).toBeNull();
  // Ket's own flag call joins the span it was made in; the ingest flush and the bootstrap carry nothing
  const checkout = spans.find((x) => x.name === "checkout") as Span;
  expect(s["/f/v1/evaluate"]).toMatch(new RegExp(`^00-${checkout.traceId}-`));
  for (const [p, v] of Object.entries(s))
    if (p.startsWith("/i/v1/") || p === "/f/v1/bootstrap") expect(v, p).toBeNull();
  // every exported request span is the one its header named
  const sent = String(s["/api/data"]).split("-");
  expect(spans.some((x) => x.traceId === sent[1] && x.spanId === sent[2] && x.kind === 3)).toBe(
    true,
  );
});

test("nothing is recorded without consent", async ({ page }) => {
  await page.goto("/");
  const k = ket(page);
  await page.request.get(`${k}/__reset`);
  await page.reload();
  await page.waitForTimeout(500);
  await click(page, "fetch", /ok \/api\/data/);
  await page.goto("about:blank");
  await page.waitForTimeout(500);
  expect((await received(page, k)).spans).toEqual([]);
  expect((await seen(page, k))["/api/data"]).toBeNull();
});
