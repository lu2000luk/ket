// The lazy-load contract of custom UIs (19 §15, roadmap #375) on the fixture page of serve.mjs: a strict CSP with a
// nonce holds; no /u/v1 file downloads before its UI is needed (the banner is: no stored consent); each file is
// fetched once and the banner and the survey share one runtime chunk; a reload fetches nothing (immutable); the
// widget prefetches on hover only; a tampered file fails SRI and the built-in UI shows.
import { expect, type Page, test } from "@playwright/test";

type Counts = Record<string, number>;
type Files = { rt: string; banner: string; survey: string; widget: string };
type UiWindow = {
  ketReady: Promise<boolean>;
  ket: {
    ui: {
      show(
        slot: string,
        o?: { props?: Record<string, unknown>; fallback?: () => void },
      ): Promise<{ custom: boolean }>;
    };
  };
};

// the fixture's own endpoints answer on either origin
const api = async <T>(page: Page, path: string): Promise<T> =>
  (await page.request.get(path)).json() as Promise<T>;

function csp(page: Page) {
  const seen: string[] = [];
  page.on("console", (m) => {
    if (m.type() === "error" && /Content Security Policy/i.test(m.text())) seen.push(m.text());
  });
  page.on("pageerror", (e) => seen.push(`pageerror ${e.message}`));
  return seen;
}

const show = (page: Page, slot: string) =>
  page.evaluate(async (s) => {
    const w = window as unknown as UiWindow;
    await w.ketReady;
    const h = await w.ket.ui.show(s, {
      props: { step: 1 },
      fallback: () => {
        const p = document.createElement("p");
        p.setAttribute("data-testid", "builtin");
        p.textContent = "Built-in";
        document.body.append(p);
      },
    });
    return h.custom;
  }, slot);

test("first visit: the banner shows, nothing else downloads, the CSP holds; files load once, shared, cached", async ({
  page,
}) => {
  const violations = csp(page);
  const f = await api<Files>(page, "/__files");
  const before = await api<Counts>(page, "/__count");
  await page.goto("/");
  const delta = async () => {
    const now = await api<Counts>(page, "/__count");
    return Object.fromEntries(Object.entries(now).map(([k, v]) => [k, v - (before[k] ?? 0)]));
  };

  await expect(page.getByTestId("custom-banner")).toBeVisible();
  await expect(page.getByTestId("custom-banner")).toContainText("We use cookies");
  let d = await delta();
  expect(d[f.banner]).toBe(1);
  expect(d[f.rt]).toBe(1);
  expect(d[f.survey] ?? 0).toBe(0);
  expect(d[f.widget] ?? 0).toBe(0);

  await page.getByRole("button", { name: "Accept" }).click();
  await expect(page.getByTestId("custom-banner")).toHaveCount(0);

  // the survey downloads on show, reusing the runtime chunk the banner loaded
  expect(await show(page, "survey")).toBe(true);
  await expect(page.getByTestId("custom-survey")).toHaveText("Custom survey 1");
  expect(await show(page, "survey")).toBe(true);
  d = await delta();
  expect(d[f.survey]).toBe(1);
  expect(d[f.rt]).toBe(1);

  // intent: the widget downloads on hover only
  expect(d[f.widget] ?? 0).toBe(0);
  await page.locator("#fb").hover();
  await expect.poll(async () => (await delta())[f.widget] ?? 0).toBe(1);

  // a reload fetches nothing: the consent is stored and every file is immutable in the cache
  const atReload = await delta();
  await page.reload();
  expect(await show(page, "survey")).toBe(true);
  await expect(page.getByTestId("custom-survey").first()).toBeVisible();
  await expect(page.getByTestId("custom-banner")).toHaveCount(0);
  expect(await delta()).toEqual(atReload);
  expect(violations).toEqual([]);
});

test("a tampered file fails SRI and the built-in UI shows", async ({ page }) => {
  await page.goto("/");
  const f = await api<Files>(page, "/__files");
  await page.request.get(`/__tamper?file=${f.widget}`);
  expect(await show(page, "feedback_widget")).toBe(false);
  await expect(page.getByTestId("builtin")).toBeVisible();
  await expect(page.getByTestId("custom-widget")).toHaveCount(0);
});
