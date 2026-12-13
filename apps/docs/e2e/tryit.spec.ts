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

async function open(page: Page, path: string, closedShot?: string, slot = "") {
  await page.goto(path);
  if (closedShot) await shoot(page, closedShot);
  // wide screens open a reference page's panel by themselves (30 §7); a guide's fence waits for the opener
  const wide = (page.viewportSize()?.width ?? 0) >= 1280;
  if (slot || !wide || !(await page.locator(".ref-aside").count())) {
    const button = page.locator(`${slot} button[data-tryit-open]`.trim()).first();
    await button.scrollIntoViewIfNeeded();
    await button.click();
  }
  const panel = page.locator(".tryit-panel").first();
  await expect(panel).toBeVisible();
  return panel;
}

async function shoot(page: Page, name: string) {
  if (!process.env.SHOTS) return;
  // the run's answer (or the panel) in view
  const inView = page.locator(".tryit-panel .tp-answer, .tryit-panel");
  if (await inView.count()) await inView.last().scrollIntoViewIfNeeded();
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

    test("hook runner on the hooks page", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(
        page,
        "/docs/reference/hooks",
        undefined,
        '[data-hook="crash.report"]',
      );
      await expect(panel.getByLabel("Code")).toHaveValue(/setPriority/);
      await panel.getByRole("button", { name: "Run" }).click();
      await expect(panel.locator(".tp-status")).toHaveText("ok");
      await panel.getByRole("tab", { name: /^Effects/ }).click();
      await expect(panel.locator(".tp-json")).toContainText("crash.set_priority");
      await shoot(page, "hook");
      await panel.getByRole("tab", { name: "Context" }).click();
      await panel.getByLabel("Fixture").selectOption({ index: 1 });
      await panel.getByRole("button", { name: "Run" }).click();
      await expect(panel.locator(".tp-status")).toHaveText("ok");
      await expect(panel.getByRole("tab", { name: /^Effects/ })).toHaveCount(0);
      await shoot(page, "hook-context");
      // a script that never ends is stopped after 2 s
      await panel.getByRole("tab", { name: "Code" }).click();
      await panel.getByLabel("Code").fill("crash.report = async () => {\n  while (true) {}\n};");
      await panel.getByRole("button", { name: "Run" }).click();
      await expect(panel.locator(".tp-status")).toHaveText("stopped", { timeout: 5000 });
      expect(off).toEqual([]);
    });

    test("script runner on the globals page", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(
        page,
        "/docs/reference/scripts/globals",
        undefined,
        '[data-script="utils"]',
      );
      await expect(panel.getByLabel("Code")).toHaveValue(/smartDecide/);
      await panel.getByRole("button", { name: "Run" }).click();
      await expect(panel.locator(".tp-status")).toHaveText("ok");
      await shoot(page, "script");
      expect(off).toEqual([]);
    });

    test("webhook sign and verify", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/webhook-events", undefined, "[data-webhook]");
      await panel.getByRole("button", { name: "Sign" }).click();
      await expect(panel.locator(".tp-pre")).toContainText("webhook-signature: v1,");
      await shoot(page, "webhook");
      await panel.getByRole("button", { name: "Verify" }).click();
      await panel.getByRole("button", { name: "Verify" }).click();
      await expect(panel.locator(".tp-status")).toHaveText("verified");
      await shoot(page, "webhook-verify");
      expect(off).toEqual([]);
    });

    test("bill.toml check and dry run", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/bill-toml", undefined, "[data-bill]");
      await expect(panel.locator(".tp-status")).toHaveText("valid");
      await panel.getByRole("tab", { name: "Docker" }).click();
      await expect(panel.locator(".tp-pre")).toContainText("docker run");
      await shoot(page, "bill");
      await panel.getByRole("tab", { name: "Check" }).click();
      const editor = panel.getByLabel("bill.toml");
      await editor.fill((await editor.inputValue()).replace(/schema = 1/, "schema = 2"));
      await expect(panel.locator(".tp-status")).toHaveText("exit 2");
      await shoot(page, "bill-error");
      expect(off).toEqual([]);
    });

    test(".env check", async ({ page, baseURL }) => {
      const off = offOrigin(page, baseURL as string);
      const panel = await open(page, "/docs/reference/env-vars", undefined, "[data-env]");
      await expect(panel.locator(".tp-problems")).toContainText("KET_HTTP_PORT");
      await shoot(page, "env");
      await panel.getByRole("tab", { name: "Effective" }).click();
      await expect(panel.locator(".tp-table")).toContainText("KET_PUBLIC_URL");
      await shoot(page, "env-effective");
      expect(off).toEqual([]);
    });
  });
