import { expect, type Page, test } from "@playwright/test";

// 30 §17 "E2E": a try-it panel of each kind answers from the in-browser mock; no request leaves the origin.
// With SHOTS set, the opened panels are also shot (light and dark, 1280 and 768) into e2e/shots.

// every http(s) request the page makes (workers included), other than the docs origin's
function offOrigin(page: Page, base: string) {
  const origin = new URL(base).origin;
  const off: string[] = [];
  page.context().on("request", (r) => {
    const url = new URL(r.url());
    if (["http:", "https:"].includes(url.protocol) && url.origin !== origin) off.push(r.url());
  });
  return off;
}

async function open(page: Page, path: string, closedShot?: string) {
  await page.goto(path);
  if (closedShot) await shoot(page, closedShot);
  // wide screens open a reference page's panel by themselves (30 §7); a guide's fence waits for the opener
  const wide = (page.viewportSize()?.width ?? 0) >= 1280;
  if (!wide || !(await page.locator(".ref-aside").count()))
    await page.locator("button[data-tryit-open]").first().click();
  const panel = page.locator(".tryit-panel").first();
  await expect(panel).toBeVisible();
  return panel;
}

async function shoot(page: Page, name: string) {
  if (!process.env.SHOTS) return;
  for (const theme of ["light", "dark"] as const) {
    // the theme class is set once at load (`_config.js`); switch it in place so the open panel stays
    await page.evaluate(
      (t) => document.documentElement.classList.toggle("dark", t === "dark"),
      theme,
    );
    await page.evaluate(() => document.fonts.ready);
    await page.screenshot({
      path: `e2e/shots/tryit-${name}-${theme}-${page.viewportSize()?.width}.png`,
    });
    expect(
      await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth),
    ).toBe(true);
  }
}

for (const width of process.env.SHOTS ? [1280, 768] : [1280])
  test.describe(`${width}`, () => {
    test.use({ viewport: { width, height: 900 } });

    test("REST panel on an Op page", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/api/flags/flags.list", "closed");
      await panel.getByRole("button", { name: "Send" }).click();
      await expect(panel.locator(".tp-status")).toHaveText(/^200/);
      await expect(panel.locator(".tp-json")).toContainText("flags");
      await shoot(page, "rest");
      await panel.getByRole("tab", { name: "Headers" }).click();
      await expect(panel.locator(".tp-headers")).toContainText("ket-request-id");
      expect(off).toEqual([]);
    });

    test("MCP tab on an Op page", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/api/flags/flags.create");
      await panel.getByRole("tab", { name: "MCP" }).click();
      await panel.getByRole("button", { name: "Call" }).click();
      await expect(panel.locator(".tp-json")).toContainText("result");
      await shoot(page, "mcp");
      expect(off).toEqual([]);
    });

    test("MCP console on a toolset page", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/mcp/flags");
      await panel.getByLabel("Method").selectOption("tools/list");
      await panel.getByRole("button", { name: "List" }).click();
      await expect(panel.locator(".tp-meta").first()).toContainText("tools");
      await shoot(page, "toolset");
      expect(off).toEqual([]);
    });

    test("tryit fence in a guide", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/guides/exporting");
      await expect(panel.locator("textarea, input").first()).toBeVisible();
      await panel.getByRole("button", { name: "Send" }).click();
      await expect(panel.locator(".tp-status")).toBeVisible();
      await shoot(page, "fence");
      await panel.getByRole("button", { name: "Close" }).click();
      await expect(page.locator(".tryit-panel")).toHaveCount(0);
      expect(off).toEqual([]);
    });
  });
