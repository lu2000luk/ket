// S-UI2 (SPA served Phoenix-style, strict CSP) and S-UI3 (coss ui + Base UI, CSP + axe).
import AxeBuilder from "@axe-core/playwright";
import { expect, type Page, test } from "@playwright/test";
import { mockApi } from "./api-fixture";

// Collects every CSP violation (DOM event) and CSP console errors (covers worker contexts).
async function watch(page: Page) {
  const seen: string[] = [];
  await page.addInitScript(() => {
    document.addEventListener("securitypolicyviolation", (e) =>
      console.error(`CSPV ${e.violatedDirective} ${e.blockedURI}`),
    );
  });
  page.on("console", (m) => {
    // CSPV = the DOM event above; the console form also catches worker contexts. Keep a short key only.
    const t = m.text();
    if (m.type() === "error" && /CSPV|Content Security Policy/i.test(t))
      seen.push(t.startsWith("CSPV") ? t : `CSPC ${t.match(/directive '([a-z-]+)/)?.[1]}`);
  });
  // Known Start SPA-shell warning at "/" only (React recovers by client-rendering); not CSP, see docs/spikes/S-UI.md.
  page.on("pageerror", (e) => /error #418/.test(e.message) || seen.push(`pageerror ${e.message}`));
  return seen;
}

const tally = (s: string[]) => {
  const n: Record<string, number> = {};
  for (const k of s) n[k] = (n[k] ?? 0) + 1;
  return JSON.stringify(n);
};

const axe = (page: Page) =>
  new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"]).analyze();

test.describe("S-UI2 shell, deep links, CSP", () => {
  const routes: [string, string][] = [
    ["/", "Production overview"],
    ["/login", "Sign in"],
    ["/spike/gallery", "Component gallery"],
    ["/acme/web/prod/scripts/abc123", "abc123"],
  ];
  for (const [path, heading] of routes) {
    test(`deep link ${path}`, async ({ page }) => {
      const seen = await watch(page);
      await mockApi(page, { signedIn: path !== "/login" });
      const res = await page.goto(path);
      expect(res?.status()).toBe(200);
      await expect(page.getByRole("heading", { level: 1 })).toHaveText(heading);
      expect(seen).toEqual([]);
    });
  }

  test("shell has no inline script; assets immutable and precompressed; missing asset 404", async ({
    request,
  }) => {
    const html = await (await request.get("/spike/gallery")).text();
    expect(html).not.toMatch(/<script(?![^>]*\ssrc=)/);
    const src = html.match(/src="(\/assets\/[^"]+\.js)"/)?.[1] as string;
    const js = await request.get(src, { headers: { "accept-encoding": "br" } });
    expect(js.headers()["cache-control"]).toContain("immutable");
    expect(js.headers()["content-encoding"]).toBe("br");
    expect((await request.get("/assets/nope-12345.js")).status()).toBe(404);
  });

  test("Monaco loads from own origin with workers, zero CSP violations", async ({ page }) => {
    const seen = await watch(page);
    const workers: string[] = [];
    page.on("worker", (w) => workers.push(w.url()));
    await mockApi(page);
    await page.goto("/acme/web/prod/scripts/abc123");
    await expect(page.locator(".monaco-editor")).toBeVisible({ timeout: 15_000 });
    await expect.poll(() => workers.length, { timeout: 15_000 }).toBeGreaterThan(0);
    await page.waitForTimeout(1500); // let the TS worker start and style injection settle
    console.log(
      `MONACO workers=${workers.map((w) => w.split("/").pop()).join(",")} csp=${tally(seen)}`,
    );
    expect(seen).toEqual([]);
  });
});

test.describe("S-UI3 component gallery", () => {
  test("zero CSP violations and axe clean, including open popups", async ({ page }) => {
    const seen = await watch(page);
    await page.goto("/spike/gallery");
    await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
    const found: string[] = [];
    const scan = async (label: string) => {
      const r = await axe(page);
      for (const v of r.violations)
        found.push(`${label}: ${v.id} ${v.nodes.map((n) => n.target.join(" ")).join(" | ")}`);
    };
    await scan("idle");
    for (const name of ["Dialog", "Menu", "Popover"]) {
      await page.getByRole("button", { name, exact: true }).click();
      await page.waitForTimeout(400);
      await scan(`${name} open`);
      await page.keyboard.press("Escape");
      await page.waitForTimeout(300);
    }
    await page.getByRole("combobox", { name: "Environment" }).click();
    await page.waitForTimeout(400);
    await scan("Select open");
    await page.keyboard.press("Escape");
    await page.getByRole("button", { name: "Tooltip", exact: true }).hover();
    // it opens after a delay: scan it faded in, not halfway
    await expect(page.locator('[data-slot="tooltip-popup"]')).toBeVisible();
    await page.waitForTimeout(500);
    await scan("Tooltip open");
    await page.getByRole("button", { name: "Toast", exact: true }).click();
    await page.waitForTimeout(500);
    await scan("Toast shown");
    console.log(`GALLERY axe violations: ${JSON.stringify(found)}; csp: ${tally(seen)}`);
    expect(found).toEqual([]);
    expect(seen).toEqual([]);
  });
});
