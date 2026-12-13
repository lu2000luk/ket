import { expect, test } from "@playwright/test";

// Screenshot review (30 §7, apps/web/DESIGN.md): light and dark at 1280, 768 and 390 into e2e/shots (gitignored).
// A shot fails when the page scrolls sideways.
const PAGES = [
  ["home", "/docs/"],
  ["guide", "/docs/admin/alerts"],
  ["group", "/docs/hosting"],
  ["get-started", "/docs/get-started"],
  ["what-is-ket", "/docs/get-started/what-is-ket"],
  ["quickstart", "/docs/get-started/quickstart"],
  ["first-event", "/docs/get-started/first-event"],
  ["first-flag", "/docs/get-started/first-flag"],
  ["first-script", "/docs/get-started/first-script"],
  ["sdks", "/docs/get-started/sdks"],
  ["sdk-browser", "/docs/get-started/sdks/browser"],
  ["sdk-nextjs", "/docs/get-started/sdks/nextjs"],
  ["sdk-otel", "/docs/get-started/sdks/opentelemetry"],
  ["troubleshooting", "/docs/get-started/troubleshooting"],
  ["scripts-tab", "/docs/scripts"],
  ["admin-tab", "/docs/admin"],
  ["op", "/docs/reference/api/flags/flags.list"],
  ["op-write", "/docs/reference/api/flags/flags.create"],
  ["op-errors", "/docs/reference/api/flags/flags.create#errors"],
  ["hook-section", "/docs/reference/hooks#ai.onRequest.initialPickModel"],
  ["event-section", "/docs/reference/webhook-events#events"],
  ["global-section", "/docs/reference/scripts/globals#utils"],
  ["toolset", "/docs/reference/mcp/flags"],
  ["hooks", "/docs/reference/hooks"],
  ["webhooks", "/docs/reference/webhook-events"],
  ["globals", "/docs/reference/scripts/globals"],
  ["env", "/docs/reference/env-vars"],
  ["errors", "/docs/reference/errors"],
  ["perms", "/docs/reference/permissions"],
  ["bill", "/docs/reference/bill-toml"],
  ["compliance", "/docs/admin/compliance/dsr-api"],
  ["search-page", "/docs/search?q=backup+restore"],
  ["search-page-empty", "/docs/search?q=zzzzqqq"],
] as const;

for (const [name, path] of PAGES)
  for (const theme of ["light", "dark"] as const)
    for (const width of [1280, 768, 390])
      test(`${name} ${theme} ${width}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme: theme });
        await page.setViewportSize({ width, height: 900 });
        await page.goto(path);
        await page.evaluate(() => document.fonts.ready);
        await page.screenshot({ path: `e2e/shots/${name}-${theme}-${width}.png` });
        expect(
          await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth),
        ).toBe(true);
      });

// the search dialog: results, filters by kind, no results, recent searches
const DIALOG = [
  ["search", "flags"],
  ["search-env", "KET_PUBLIC"],
  ["search-none", "zzzzqqq"],
  ["search-recent", ""],
] as const;
for (const [name, q] of DIALOG)
  for (const theme of ["light", "dark"] as const)
    for (const width of [1280, 768, 390])
      test(`${name} ${theme} ${width}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme: theme });
        await page.setViewportSize({ width, height: 900 });
        await page.addInitScript(() =>
          localStorage.setItem(
            "ket-docs:recent-searches",
            JSON.stringify(["flags.list", "backup restore"]),
          ),
        );
        await page.goto("/docs/guides/alerts");
        await page.evaluate(() => document.fonts.ready);
        await page.keyboard.press("Control+k");
        const dialog = page.getByRole("dialog", { name: "Search docs" });
        await dialog.getByRole("combobox", { name: "Search docs" }).fill(q);
        await expect(
          dialog.getByRole("listbox", { name: "Results" }).getByRole("option").first(),
        ).toBeVisible();
        await page.waitForTimeout(200);
        await page.screenshot({ path: `e2e/shots/${name}-${theme}-${width}.png` });
      });

// page actions (30 §10.4): the menu open, and the MCP dialog
for (const [name, item] of [
  ["page-actions", null],
  ["mcp-dialog", "Connect to MCP"],
] as const)
  for (const theme of ["light", "dark"] as const)
    for (const width of [1280, 768, 390])
      test(`${name} ${theme} ${width}`, async ({ page }) => {
        await page.emulateMedia({ colorScheme: theme });
        await page.setViewportSize({ width, height: 900 });
        await page.goto("/docs/guides/alerts");
        await page.evaluate(() => document.fonts.ready);
        await page.getByRole("button", { name: "More page actions" }).click();
        if (item) await page.getByRole("menuitem", { name: item }).click();
        await page.waitForTimeout(200);
        await page.screenshot({ path: `e2e/shots/${name}-${theme}-${width}.png` });
      });
