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

test("search by keyboard: an Op by operationId, a hook, an env var and a guide section", async ({
  page,
}) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto("/docs/guides/alerts");
  const dialog = page.getByRole("dialog", { name: "Search docs" });
  const input = dialog.getByRole("combobox", { name: "Search docs" });
  const search = async (key: string, q: string, url: RegExp, downs = 0) => {
    await page.keyboard.press(key);
    await expect(input).toBeFocused();
    await input.fill(q);
    await expect(
      dialog.getByRole("listbox", { name: "Results" }).getByRole("option").first(),
    ).toBeVisible();
    for (let i = 0; i < downs; i++) await page.keyboard.press("ArrowDown");
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(url);
    await expect(dialog).toBeHidden();
  };
  await search("Control+k", "flags.list", /\/docs\/reference\/api\/flags\/flags\.list$/);
  await search(
    "/",
    "initialPickModel",
    /\/docs\/reference\/hooks#ai\.onRequest\.initialPickModel$/,
  );
  await search("/", "KET_PUBLIC_URL", /\/docs\/reference\/env-vars#ket_public_url$/);
  await expect(page.locator("#ket_public_url")).toBeInViewport();
  await search("Control+k", "backup restore", /\/docs\/guides\/self-hosting\/backups#restore$/);

  // recent searches, arrows wrap, a kind filter, Esc closes
  await page.keyboard.press("Control+k");
  await input.fill("");
  const options = dialog.getByRole("listbox", { name: "Results" }).getByRole("option");
  await expect(options.first()).toHaveText("backup restore");
  await page.keyboard.press("ArrowUp");
  await expect(options.last()).toHaveAttribute("aria-selected", "true");
  await page.keyboard.press("Enter");
  await expect(input).toHaveValue("flags.list");
  await dialog.getByRole("combobox", { name: "Type" }).selectOption("hook");
  await input.fill("onRequest");
  await expect(dialog.getByRole("listbox").locator("[role=presentation]").first()).toHaveText(
    "Hooks",
  );
  await expect(dialog.getByRole("option", { name: /Ask ChatGPT/ })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
});

test("the search page works without JavaScript; api/search answers JSON", async ({
  browser,
  request,
}) => {
  const ctx = await browser.newContext({ javaScriptEnabled: false });
  const page = await ctx.newPage();
  await page.goto("/docs/guides/alerts");
  await page.getByRole("link", { name: "Search" }).click();
  await expect(page).toHaveURL(/\/docs\/search$/);
  await page.getByRole("searchbox", { name: "Search docs" }).fill("KET_PUBLIC_URL");
  await page.getByRole("searchbox", { name: "Search docs" }).press("Enter");
  await expect(page).toHaveURL(/\/docs\/search\?q=KET_PUBLIC_URL/);
  const first = page
    .locator("article, main")
    .getByRole("link")
    .filter({ hasText: "KET_PUBLIC_URL" })
    .first();
  await expect(first).toHaveAttribute("href", "/docs/reference/env-vars#ket_public_url");
  await ctx.close();

  const ok = await request.get("/docs/api/search?q=flags.list&kind=op&limit=3");
  expect(ok.status()).toBe(200);
  const body = await ok.json();
  expect(body.results).toHaveLength(3);
  expect(body.results[0]).toMatchObject({
    title: "flags.list",
    kind: "op",
    url: "/docs/reference/api/flags/flags.list",
  });
  const bad = await request.get("/docs/api/search?q=x&limit=500&kind=nope");
  expect(bad.status()).toBe(400);
  expect(bad.headers()["content-type"]).toContain("application/problem+json");
  expect((await bad.json()).details).toEqual({
    kind: "unknown kind",
    limit: "an integer from 1 to 50",
  });
  expect((await request.get("/docs/api/search?q=x&version=9.9")).status()).toBe(404);
});
