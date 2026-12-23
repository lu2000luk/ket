// The signing and verification pages as the server sends them (pages.json, recorded by
// server/test/ket/legal/envelopes_test.exs), with their own script, style, fonts and policy: drawing, the preview in the
// document, sending once, hashing in the browser, no layout shift, no refused resource.
import { mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { expect, type Page, test } from "@playwright/test";

type Recorded = { name: string; status: number; csp: string; body: string };
const here = import.meta.dirname;
const STATIC = join(here, "../../../../server/priv/static/sign");
const css = readFileSync(join(STATIC, "page.css"), "utf8").trim();
const pages = JSON.parse(readFileSync(join(here, "pages.json"), "utf8")) as Recorded[];
const SHOTS = process.env.SIGN_SHOTS === "1";
const OUT = join(here, "../shots/sign");
const PDF = `%PDF-1.4
1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj 2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]>>endobj trailer<</Root 1 0 R>>`;

/** Opens page `name`; a post is kept in `posts` and answered with page `then`. */
async function open(page: Page, name: string, then = "done") {
  const posts: URLSearchParams[] = [];
  const problems: string[] = [];
  page.on("console", (m) => {
    if (/Content Security Policy|violates/i.test(m.text())) problems.push(m.text());
  });
  page.on("pageerror", (e) => problems.push(e.message));
  await page.route("**/*", (route) => {
    const { pathname } = new URL(route.request().url());
    const file = /\/p\/v1\/sign\/(sign\.js|hand-\w+\.woff2)$/.exec(pathname)?.[1];
    if (file)
      return route.fulfill({
        body: readFileSync(join(STATIC, file)),
        contentType: file.endsWith("js") ? "text/javascript" : "font/woff2",
      });
    if (pathname.endsWith(".pdf"))
      return route.fulfill({ body: PDF, contentType: "application/pdf" });
    if (!/\/p\/v1\/(sign\/TOKEN|legal\/verify)$/.test(pathname))
      return route.fulfill({ status: 404 });
    const post = route.request().method() === "POST";
    if (post) posts.push(fields(route.request().postData() ?? ""));
    const p = pages.find((x) => x.name === (post ? then : name)) as Recorded;
    return route.fulfill({
      status: p.status,
      contentType: "text/html; charset=utf-8",
      headers: { "content-security-policy": p.csp },
      body: p.body.replace("{{page.css}}", css),
    });
  });
  await page.goto(name.startsWith("verify") ? "/p/v1/legal/verify" : "/p/v1/sign/TOKEN");
  return { posts, problems };
}

function fields(body: string): URLSearchParams {
  if (!body.startsWith("--")) return new URLSearchParams(body);
  const out = new URLSearchParams();
  for (const m of body.matchAll(
    /name="(\w+)"(; filename)?[^\r]*\r\n(?:content-type[^\r]*\r\n)?\r\n([\s\S]*?)\r\n--/gi,
  ))
    out.append(m[1], m[2] ? "FILE" : m[3]);
  return out;
}

async function shot(page: Page, name: string) {
  if (!SHOTS) return;
  mkdirSync(OUT, { recursive: true });
  for (const colorScheme of ["light", "dark"] as const)
    for (const width of [1280, 768, 390]) {
      await page.emulateMedia({ colorScheme, reducedMotion: "reduce" });
      await page.setViewportSize({ width, height: 860 });
      await page.waitForTimeout(150);
      await page.screenshot({
        path: join(OUT, `${name}-${colorScheme}-${width}.png`),
        fullPage: true,
      });
    }
  await page.emulateMedia({ colorScheme: "light", reducedMotion: null });
  await page.setViewportSize({ width: 1280, height: 860 });
}

async function draw(page: Page) {
  const pad = page.locator("canvas");
  await pad.scrollIntoViewIfNeeded();
  const b = (await pad.boundingBox()) as { x: number; y: number; width: number; height: number };
  const at = (x: number, y: number) => [b.x + x * b.width, b.y + y * b.height] as const;
  await page.mouse.move(...at(0.12, 0.7));
  await page.mouse.down();
  for (let i = 1; i <= 40; i++)
    await page.mouse.move(...at(0.12 + i * 0.017, 0.5 + 0.28 * Math.sin(i / 2.1) * (1 - i / 60)));
  await page.mouse.up();
  await page.mouse.move(...at(0.2, 0.85));
  await page.mouse.down();
  await page.mouse.move(...at(0.75, 0.78), { steps: 12 });
  await page.mouse.up();
}

/** layout shifts nobody caused, from now on */
const shifts = (page: Page) =>
  page.evaluate(() => {
    const w = window as unknown as { shift: number };
    w.shift = 0;
    new PerformanceObserver((l) => {
      for (const e of l.getEntries() as (PerformanceEntry & {
        value: number;
        hadRecentInput: boolean;
      })[])
        if (!e.hadRecentInput) w.shift += e.value;
    }).observe({ type: "layout-shift", buffered: true });
  });

test("every recorded page renders under its own policy", async ({ page }) => {
  for (const { name } of pages) {
    const { problems } = await open(page, name);
    await expect(page.getByRole("heading", { level: 1 }).first()).toBeVisible();
    const wide = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    expect(wide, name).toBeLessThanOrEqual(0);
    await shot(page, name);
    expect(problems, name).toEqual([]);
    await page.unrouteAll();
  }
});

test("typed: the document shows the signature while one writes; one click, one post", async ({
  page,
}) => {
  const { posts, problems } = await open(page, "sign");
  await shifts(page);
  const mine = page.locator("[data-fill=signature]");
  await expect(mine.locator(".hand.flow")).toHaveText("Erika Muster");
  await page.getByLabel("Full name").fill("Erika M. Muster");
  await page.locator("[name=hand][value=ink]").check();
  await expect(mine.locator(".hand.ink")).toHaveText("Erika M. Muster");
  await page.locator("[name=consent]").check();
  await page.getByRole("button", { name: "Sign", exact: true }).dblclick();
  await expect(page.locator(".seal")).toBeVisible();
  expect(posts).toHaveLength(1);
  expect(Object.fromEntries(posts[0])).toMatchObject({
    step: "sign",
    kind: "typed",
    hand: "ink",
    name: "Erika M. Muster",
    consent: "1",
  });
  expect(problems).toEqual([]);
});

test("drawn: nothing sent without a signature, undo, and what was drawn is in the document", async ({
  page,
}) => {
  const { posts, problems } = await open(page, "sign");
  await shifts(page);
  // both ways to sign take the same room: nothing below moves
  const below = () =>
    page.locator("[name=consent]").evaluate((el) => (el as HTMLElement).offsetTop);
  for (const width of [390, 1280]) {
    await page.setViewportSize({ width, height: 860 });
    const at = await below();
    await page.locator("[name=kind][value=drawn]").check();
    await expect(page.locator("canvas")).toBeVisible();
    expect(await below()).toBe(at);
    await page.locator("[name=kind][value=typed]").check();
    await expect(page.locator("canvas")).toBeHidden();
    expect(await below()).toBe(at);
  }
  await page.locator("[name=kind][value=drawn]").check();
  await page.locator("[name=consent]").check();
  await page.getByRole("button", { name: "Sign", exact: true }).click();
  await expect(page.locator("#e-strokes")).not.toBeEmpty();
  expect(posts).toHaveLength(0);
  await draw(page);
  await expect(page.locator("#e-strokes")).toBeEmpty();
  await expect(page.locator("[data-fill=signature] svg")).toBeVisible();
  await page.locator("[data-undo]").click();
  expect(JSON.parse(await page.locator("[name=strokes]").inputValue())).toHaveLength(1);
  await shot(page, "sign-drawn");
  expect(await page.evaluate(() => (window as unknown as { shift: number }).shift)).toBeLessThan(
    0.02,
  );
  await page.getByRole("button", { name: "Sign", exact: true }).click();
  await expect(page.locator(".seal")).toBeVisible();
  expect(JSON.parse(posts[0].get("strokes") as string)[0].length).toBeGreaterThan(10);
  expect(posts[0].get("kind")).toBe("drawn");
  expect(problems).toEqual([]);
});

test("verify: the file stays in the browser, its hash is sent", async ({ page }) => {
  const { posts } = await open(page, "verify", "verify-ok");
  await page
    .locator("[type=file]")
    .setInputFiles({ name: "a.pdf", mimeType: "application/pdf", buffer: Buffer.from("abc") });
  await expect(page.locator(".result.ok")).toBeVisible();
  expect(Object.fromEntries(posts[0])).toEqual({
    hash: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  });
});

test("without JavaScript: typed signatures and an upload", async ({ browser }) => {
  const context = await browser.newContext({
    javaScriptEnabled: false,
    baseURL: "https://ket.example.com",
  });
  const page = await context.newPage();
  const { posts } = await open(page, "sign");
  await expect(page.locator(".switch")).toBeHidden();
  await expect(page.locator("canvas")).toBeHidden();
  await page.locator("[name=consent]").check();
  await page.getByRole("button", { name: "Sign", exact: true }).click();
  await expect(page.locator(".seal")).toBeVisible();
  expect(posts[0].get("name")).toBe("Erika Muster");
  await context.close();
});
