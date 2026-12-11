import { expect, test } from "@playwright/test";

// 30 §17 "E2E": the built docker target as react-router-serve serves it.

test("health, config and markdown twins", async ({ request }) => {
  const health = await request.get("/docs/_health");
  expect(health.status()).toBe(200);
  expect((await health.json()).status).toBe("ok");

  const config = await request.get("/docs/_config.js");
  expect(config.headers()["content-type"]).toContain("text/javascript");
  expect(await config.text()).toContain('"copy":false');

  const md = await request.get("/docs/admin/alerts.md");
  expect(md.headers()["content-type"]).toBe("text/markdown; charset=utf-8");
  expect((await md.text()).startsWith("# ")).toBe(true);

  const home = await request.get("/docs/index.md");
  expect(await home.text()).toContain("[Guides](/docs/guides.md)");

  const negotiated = await request.get("/docs/admin/alerts", {
    headers: { accept: "text/markdown" },
  });
  expect(negotiated.headers()["content-type"]).toBe("text/markdown; charset=utf-8");

  expect((await request.get("/docs/guides/nope")).status()).toBe(404);
  expect((await request.get("/docs/guides/nope.md")).status()).toBe(404);
});

test("moved pages answer on their old paths (30 §6.2)", async ({ request }) => {
  for (const [old, now] of [
    ["/docs/guides/alerts", "/docs/admin/alerts"],
    ["/docs/guides/self-hosting", "/docs/hosting"],
    ["/docs/guides/self-hosting/docker", "/docs/hosting/docker"],
    ["/docs/compliance/dsr-api", "/docs/admin/compliance/dsr-api"],
    ["/docs/features", "/docs/get-started/features"],
  ]) {
    const r = await request.get(old, { maxRedirects: 0 });
    expect(r.status(), old).toBe(301);
    expect(new URL(r.headers().location, "http://x").pathname, old).toBe(now);
  }
});

test("page, sidebar, TOC, switches and client navigation", async ({ page }) => {
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/docs/admin/alerts");
  await expect(page.locator("article h1")).toHaveText("Alerts");
  await expect(page).toHaveTitle(/Alerts · Ket docs/);
  await expect(page.locator("html")).toHaveAttribute("data-f-copy", "off");
  await expect(page.locator('aside[aria-label="Pages"] a[aria-current="page"]')).toHaveText(
    "Alerts",
  );
  await expect(page.getByRole("navigation", { name: "On this page" })).toBeVisible();
  await expect(page.locator('header a[aria-current="page"]').first()).toHaveText("Admin");
  await page.evaluate(() => {
    (window as unknown as { marker: number }).marker = 1;
  });
  await page
    .locator('aside[aria-label="Pages"]')
    .getByRole("link", { name: "Connecting app databases" })
    .click();
  await expect(page).toHaveURL(/\/docs\/admin\/connectors$/);
  await expect(page.locator("article h1")).toHaveText(/Connecting app databases/);
  expect(await page.evaluate(() => (window as unknown as { marker?: number }).marker)).toBe(1);
  // `]` goes to the next page
  await page.keyboard.press("]");
  await expect(page).not.toHaveURL(/\/docs\/admin\/connectors$/);
});

test("phone width: the sidebar is a sheet and the page never scrolls sideways", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("/docs/reference/api/flags/flags.list");
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(
    true,
  );
  await page.getByRole("button", { name: "Menu" }).click();
  const sheet = page.getByRole("dialog", { name: "Navigation" });
  await expect(sheet).toBeVisible();
  await expect(sheet.locator('a[aria-current="page"]').last()).toHaveText("flags.list");
  await page.keyboard.press("Escape");
  await expect(sheet).toBeHidden();
});

test("pages work without JavaScript", async ({ browser }) => {
  const ctx = await browser.newContext({ javaScriptEnabled: false });
  const page = await ctx.newPage();
  await page.goto("/docs/hosting/docker");
  await expect(page.locator("article h1")).toBeVisible();
  await expect(page.locator("article figure.code").first()).toBeVisible();
  await expect(page.locator("article [data-copy]").first()).toBeHidden();
  await ctx.close();
});
