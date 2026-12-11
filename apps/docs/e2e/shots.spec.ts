import { expect, test } from "@playwright/test";

// Screenshot review (30 §7, apps/web/DESIGN.md): light and dark at 1280, 768 and 390 into e2e/shots (gitignored).
// A shot fails when the page scrolls sideways.
const PAGES = [
  ["home", "/docs/"],
  ["guide", "/docs/guides/alerts"],
  ["group", "/docs/guides/self-hosting"],
  ["op", "/docs/reference/api/flags/flags.list"],
  ["compliance", "/docs/compliance/dsr-api"],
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
