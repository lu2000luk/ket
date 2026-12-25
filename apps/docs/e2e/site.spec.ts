import { expect, type Page, test } from "@playwright/test";

// 30 §17 "E2E": the built docker target as react-router-serve serves it.

test("health, config and markdown twins", async ({ request }) => {
  const health = await request.get("/docs/_health");
  expect(health.status()).toBe(200);
  expect((await health.json()).status).toBe("ok");

  const config = await request.get("/docs/_config.js");
  expect(config.headers()["content-type"]).toContain("text/javascript");
  expect(await config.text()).toContain('"feedback":true');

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
  await expect(page.locator("html")).toHaveAttribute("data-f-feedback", "on");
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

/** The scripts a page asked for, by file name without the hash. */
function scriptsOf(page: Page) {
  const out: string[] = [];
  page.on("request", (r) => {
    const name = /\/assets\/([\w.-]+)-[\w-]{8}\.js$/.exec(new URL(r.url()).pathname)?.[1];
    if (name) out.push(name);
  });
  return out;
}

test("prose loads no app until a control is reached; what comes first is replayed (30 §16)", async ({
  page,
}) => {
  const scripts = scriptsOf(page);
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/docs/admin/alerts", { waitUntil: "networkidle" });
  expect(scripts).toEqual(["boot"]);
  // the heading being read is marked without the app
  await page
    .locator("article h2")
    .nth(1)
    .evaluate((h) => h.scrollIntoView());
  await expect(page.locator('.toc a[aria-current="location"]')).toHaveCount(1);
  // a click before the app: held, then done once, in place
  const dark = () => page.evaluate(() => document.documentElement.classList.contains("dark"));
  const before = await dark();
  await page.getByRole("button", { name: /Toggle theme/ }).evaluate((b: HTMLElement) => b.click());
  await expect.poll(dark).toBe(!before);
  expect(scripts).toContain("entry.client");
  // the document's hydration data has no second copy of the article
  const html = await (await page.request.get("/docs/admin/alerts")).text();
  expect(html.split('class="heading-link"').length - 1).toBe(
    await page.locator("article .heading-link").count(),
  );

  // a shortcut before the app
  await page.goto("/docs/admin/alerts", { waitUntil: "networkidle" });
  await page.keyboard.press("t");
  await expect.poll(dark).toBe(before);
});

test("links work when the app cannot load", async ({ page }) => {
  await page.route(/\/assets\/entry\.client/, (r) => r.abort());
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/docs/admin/alerts");
  await page
    .locator('aside[aria-label="Pages"]')
    .getByRole("link", { name: "Connecting app databases" })
    .click();
  await expect(page).toHaveURL(/\/docs\/admin\/connectors$/);
  await expect(page.locator("article h1")).toHaveText(/Connecting app databases/);
});

test("copying works in the reader's own tap, before and without the app", async ({
  page,
  context,
}) => {
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  const scripts = scriptsOf(page);
  // Windows keeps CRLF on the clipboard
  const clipboard = async () =>
    (await page.evaluate(() => navigator.clipboard.readText())).replaceAll("\r\n", "\n");
  // the app never arrives: what is copied, the tap itself copied
  await page.route(/\/assets\/entry\.client/, () => {});
  await page.goto("/docs/hosting/docker", { waitUntil: "networkidle" });
  const block = page.locator("article figure.code").first();
  await block.locator("[data-copy]").click();
  await expect(block.locator("[data-copied]")).toHaveAttribute("aria-label", "Copied");
  expect(await clipboard()).toBe(
    ((await block.locator("pre").first().textContent()) ?? "").replace(/\n$/, ""),
  );
  expect(scripts).toEqual(["boot"]);
  await page.getByRole("button", { name: "Copy page" }).click();
  await expect.poll(clipboard).toMatch(/^# /);

  // a refused copy says so and leaves the code selected
  await page.evaluate(() => {
    navigator.clipboard.writeText = () => Promise.reject(new Error("no gesture"));
  });
  await block.locator("[data-copy]").click();
  await expect(page.getByRole("alert")).toContainText("The browser blocked copying");
  expect(await page.evaluate(() => getSelection()?.toString().length)).toBeGreaterThan(0);
});

test("a copy from before the app shows its outcome once the app is live", async ({
  page,
  context,
}) => {
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  await page.goto("/docs/admin/alerts", { waitUntil: "networkidle" });
  let twins = 0;
  page.on("request", (r) => {
    if (r.url().endsWith("/admin/alerts.md")) twins++;
  });
  await page.keyboard.press("c");
  await expect(page.getByRole("button", { name: "Copied" })).toBeVisible();
  expect(twins).toBe(1);
});

test("controls whose app cannot load say so and offer a reload", async ({ page }) => {
  let down = true;
  await page.route(/\/assets\/entry\.client/, (r) => (down ? r.abort() : r.continue()));
  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/docs/admin/alerts");
  await page.getByRole("button", { name: /Toggle theme/ }).click();
  const note = page.getByRole("alert");
  await expect(note).toContainText("Check your connection, then reload the page.");
  // down until the reload itself: an app that still arrives late takes the note away
  page.on("request", (r) => {
    if (r.isNavigationRequest()) down = false;
  });
  await note.getByRole("button", { name: "Reload" }).click();
  await expect(note).toHaveCount(0);
  await expect(page.locator("article h1")).toHaveText("Alerts");
});

test("without boot.js the page falls back to its look without JavaScript", async ({ page }) => {
  await page.route(/\/assets\/boot-/, (r) => r.fulfill({ status: 404 }));
  await page.goto("/docs/reference/hooks");
  await expect(page.locator("html")).not.toHaveClass(/\bjs\b/);
  await expect(page.getByRole("link", { name: "View as markdown" })).toBeVisible();
  await expect(page.locator(".prose h3").last()).toBeVisible();
});

test("a large reference page fills in its later sections and keeps the linked one in place", async ({
  page,
}) => {
  await page.setViewportSize({ width: 1024, height: 900 });
  const html = await (await page.request.get("/docs/reference/hooks")).text();
  expect(html).toContain("data-later");
  await page.goto("/docs/reference/hooks");
  await expect(page.locator("[data-later]")).toHaveCount(0);
  const last = page.locator(".prose h3").last();
  const id = await last.getAttribute("id");
  await page.goto("about:blank");
  await page.goto(`/docs/reference/hooks#${id}`);
  await expect(page.locator("[data-later]")).toHaveCount(0);
  await expect(page.locator(".prose h3").last()).toBeInViewport();
  // a field inside a later section
  const fieldId = await page.evaluate(
    () =>
      [...document.querySelectorAll(".prose .field")].filter((f) => !f.closest("details")).at(-1)
        ?.id,
  );
  await page.goto("about:blank");
  await page.goto(`/docs/reference/hooks#${fieldId}`);
  await expect(page.locator(`[id="${fieldId}"]`)).toBeInViewport();

  // without its file the headings stay, with a link to the markdown
  await page.route(/\/_sections\//, (r) => r.abort());
  await page.goto("about:blank");
  await page.goto("/docs/reference/hooks");
  await expect(page.locator("[data-later]")).toHaveCount(0);
  await expect(page.getByRole("link", { name: "View as markdown" })).toHaveAttribute(
    "href",
    "/docs/reference/hooks.md",
  );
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
  await search("Control+k", "backup restore", /\/docs\/hosting\/backups#restore$/);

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

test("llms.txt and the llms-full files; every llms.txt link resolves", async ({ request }) => {
  const res = await request.get("/docs/llms.txt");
  expect(res.headers()["content-type"]).toBe("text/plain; charset=utf-8");
  const text = await res.text();
  expect(text).toMatch(/^# .+\n\n> /);
  expect(text).toContain("## Optional");
  const links = [...text.matchAll(/\]\(([^)]+)\)/g)].map((m) => m[1]);
  expect(links.length).toBeGreaterThan(10);
  for (const link of links) {
    const r = await request.get(new URL(link, "http://x").pathname);
    expect(r.status(), link).toBe(200);
  }
  const full = await request.get("/docs/llms-full.txt");
  expect(Number((await full.body()).length)).toBeLessThanOrEqual(5 * 1024 * 1024);
  expect(await full.text()).toContain("<!-- source: /docs/admin/alerts.md -->");
  expect((await request.get("/docs/guides/llms-full.txt")).status()).toBe(200);
  expect((await request.get("/docs/reference/api/flags/llms-full.txt")).status()).toBe(200);
  expect((await request.get("/docs/nope/llms-full.txt")).status()).toBe(404);
});

test("the docs MCP answers on POST only", async ({ request }) => {
  expect((await request.get("/docs/mcp")).status()).toBe(405);
  const r = await request.post("/docs/mcp", {
    data: { jsonrpc: "2.0", id: 1, method: "tools/list", params: {} },
  });
  expect(r.headers()["access-control-allow-origin"]).toBe("*");
  const names = (await r.json()).result.tools.map((t: { name: string }) => t.name);
  expect(names).toContain("docs_sections");
});

test("copy page, view as markdown, open in AI and connect to MCP", async ({ page, context }) => {
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  // never leave the machine: the AI targets answer locally
  await context.route(/^https:\/\/(chatgpt\.com|claude\.ai)\//, (r) =>
    r.fulfill({ body: "ok", contentType: "text/plain" }),
  );
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto("/docs/guides/alerts");
  const copy = page.locator('button[data-feature="copy"]');
  await expect(copy).toHaveText("Copy page");
  await copy.click();
  await expect(copy).toHaveText("Copied");
  expect(await page.evaluate(() => navigator.clipboard.readText())).toMatch(/^# Alerts/);

  await page.keyboard.press("Escape");
  const more = page.getByRole("button", { name: "More page actions" });
  await more.click();
  const menu = page.getByRole("menu", { name: "Page actions" });
  await expect(menu.getByRole("menuitem")).toHaveText([
    "View as markdown",
    "Copy markdown link",
    "Open in ChatGPT",
    "Open in Claude",
    "Connect to MCP",
  ]);
  await expect(menu.getByRole("menuitem").first()).toBeFocused();
  await page.keyboard.press("ArrowDown");
  await expect(menu.getByRole("menuitem").nth(1)).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(menu).toBeHidden();
  await expect(more).toBeFocused();

  // the image is not public by default: the page is copied and the prompt asks to paste it
  await page.evaluate(() => navigator.clipboard.writeText(""));
  await more.click();
  const popup = page.waitForEvent("popup");
  await menu.getByRole("menuitem", { name: "Open in Claude" }).click();
  const url = new URL((await popup).url());
  expect(url.origin + url.pathname).toBe("https://claude.ai/new");
  expect(url.searchParams.get("q")).toContain('"Alerts"');
  await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toMatch(/^# Alerts/);

  await more.click();
  await menu.getByRole("menuitem", { name: "Connect to MCP" }).click();
  const dialog = page.getByRole("dialog", { name: "Connect to MCP" });
  await expect(dialog).toBeVisible();
  await expect(dialog.locator("pre").first()).toHaveText(/^http:\/\/127\.0\.0\.1:\d+\/docs\/mcp$/);
  await page.keyboard.press("Escape");

  // a switched-off feature hides its controls
  await page.evaluate(() => document.documentElement.setAttribute("data-f-open-in", "off"));
  await more.click();
  await expect(menu.getByRole("menuitem", { name: "Open in Claude" })).toBeHidden();
  await page.evaluate(() => document.documentElement.setAttribute("data-f-copy", "off"));
  await expect(copy).toBeHidden();
});
