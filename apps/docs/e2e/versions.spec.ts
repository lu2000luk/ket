import { expect, test } from "@playwright/test";

// 30 §11 and §15 against a build of the fixture repository with three release lines and `next`:
//   node test/fixtures/versions-repo.ts <dir>
//   DOCS_REPO_ROOT=<dir> DOCS_VERSIONS=all,next pnpm --filter @ket/docs build
//   pnpm --filter @ket/docs exec playwright test -c e2e/playwright.config.ts --project versions
// Screenshots go to e2e/shots/versions-*.png.

test("the version select keeps the path or falls back to the version's home", async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto("/docs/guides/install");
  const select = page.getByLabel("Version");
  await expect(select).toHaveText("1.2");
  await select.click();
  const menu = page.locator("details[data-feature=versions] ul");
  await expect(menu.getByRole("link")).toHaveText(["next", "1.2latest", "1.1", "1.0"]);
  await menu.getByRole("link", { name: "1.0" }).click();
  await expect(page).toHaveURL(/\/docs\/v\/1\.0\/guides\/install$/);
  await expect(page.locator("article h1")).toHaveText("Install Ket");

  // older versions: banner to the latest, canonical, links stay inside the version
  await expect(page.getByRole("link", { name: "Latest: 1.2" })).toHaveAttribute(
    "href",
    "/docs/guides/install",
  );
  await expect(page.locator('link[rel="canonical"]')).toHaveAttribute(
    "href",
    "/docs/guides/install",
  );
  await expect(page.locator('aside[aria-label="Pages"] a').first()).toHaveAttribute(
    "href",
    /^\/docs\/v\/1\.0\//,
  );

  await page.goto("/docs/guides/v12");
  await page.getByLabel("Version").click();
  await page
    .locator("details[data-feature=versions] ul")
    .getByRole("link", { name: "1.1" })
    .click();
  await expect(page).toHaveURL(/\/docs\/v\/1\.1$/);
  await expect(page.getByLabel("Version")).toHaveText("1.1");
  await expect(page.locator('link[rel="canonical"]')).toHaveAttribute("href", "/docs/");

  await page.goto("/docs/next/guides/next");
  await expect(page.locator("article h1")).toHaveText("Coming next");
  await expect(page.getByText("Unreleased docs")).toBeVisible();
});

test("each version answers its own twins, redirects, search and API", async ({ request }) => {
  expect((await request.get("/docs/v/1.1/guides/v11.md")).status()).toBe(200);
  expect((await request.get("/docs/v/1.0/guides/v11.md")).status()).toBe(404);
  expect((await request.get("/docs/guides/next")).status()).toBe(404);
  const moved = await request.get("/docs/v/1.1/guides/setup", { maxRedirects: 0 });
  expect(moved.status()).toBe(301);
  expect(moved.headers().location).toBe("/docs/v/1.1/guides/install");
  const twinMoved = await request.get("/docs/v/1.1/guides/setup.md", { maxRedirects: 0 });
  expect(twinMoved.headers().location).toBe("/docs/v/1.1/guides/install.md");
  const latestMoved = await request.get("/docs/guides/setup", { maxRedirects: 0 });
  expect(latestMoved.headers().location).toBe("/docs/guides/install");

  const one = await (await request.get("/docs/api/search?q=one+one&version=1.1")).json();
  expect(one.version).toBe("1.1");
  expect(one.results[0]).toMatchObject({ path: "guides/v11" });
  expect(one.results[0].url).toMatch(/^\/docs\/v\/1\.1\/guides\/v11/);
  const latest = await (await request.get("/docs/api/search?q=one+two&version=1.2")).json();
  expect(latest.results[0].url).toMatch(/^\/docs\/guides\/v12/);
  expect((await request.get("/docs/_search/1.0.json")).status()).toBe(200);

  const sitemap = await (await request.get("/docs/sitemap.xml")).text();
  expect(sitemap).toContain("/docs/guides/install</loc><lastmod>2026-01-05</lastmod>");
  expect(sitemap).not.toContain("/v/1.1/");
  // the docker target without DOCS_PUBLIC is a site behind an instance: robots.txt closes it
  expect(await (await request.get("/docs/robots.txt")).text()).toBe("User-agent: *\nDisallow: /\n");
});

test("edit links, last-updated dates and the 404 page", async ({ page }) => {
  await page.goto("/docs/guides/install");
  await expect(page.getByRole("link", { name: "Edit this page" })).toHaveAttribute(
    "href",
    "https://example.test/ket/edit/release/1.2/docs/guides/install.md",
  );
  await expect(page.getByText("Updated Jan 5, 2026")).toBeVisible();
  await page.goto("/docs/v/1.0/reference/api");
  await expect(page.getByRole("link", { name: "Edit source" })).toHaveAttribute(
    "href",
    "https://example.test/ket/edit/v1.0.0/server/lib/mix/tasks/ket.docs.gen.ex",
  );
  await expect(page.getByText("mix ket.docs.gen")).toBeVisible();

  const res = await page.goto("/docs/guides/instal");
  expect(res?.status()).toBe(404);
  await expect(page.getByRole("heading", { name: "Page not found" })).toBeVisible();
  await expect(
    page.getByRole("navigation", { name: "Similar pages" }).getByRole("link").first(),
  ).toHaveText("Install Ket");
});

for (const theme of ["light", "dark"] as const)
  for (const width of [1280, 768])
    test(`versions shots ${theme} ${width}`, async ({ page }) => {
      await page.emulateMedia({ colorScheme: theme });
      await page.setViewportSize({ width, height: 900 });
      await page.goto("/docs/v/1.0/guides/install");
      await page.evaluate(() => document.fonts.ready);
      await page.screenshot({
        path: `e2e/shots/versions-old-${theme}-${width}.png`,
        fullPage: true,
      });
      await page.getByLabel("Version").click();
      await page.screenshot({ path: `e2e/shots/versions-menu-${theme}-${width}.png` });
      await page.goto("/docs/guides/instal");
      await page.screenshot({ path: `e2e/shots/versions-404-${theme}-${width}.png` });
    });
