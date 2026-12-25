// The public legal pages as the server sends them (pages.json, recorded by server/test/ket_web/legal_pages_test.exs),
// with their own policy and without JavaScript: phone and desktop, light and dark, no sideways scroll, nothing refused.
import { mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { expect, type Page, test } from "@playwright/test";

type Recorded = { name: string; status: number; csp: string; body: string };
const here = import.meta.dirname;
const STATIC = join(here, "../../../../server/priv/static");
const css = (kind: string) => readFileSync(join(STATIC, kind, "page.css"), "utf8");
const pages = JSON.parse(readFileSync(join(here, "pages.json"), "utf8")) as Recorded[];
const SHOTS = process.env.LEGAL_SHOTS === "1";
const OUT = join(here, "../shots/legal");

/** Opens page `name`; a post is kept in `posts` and answered with page `then`. */
async function open(page: Page, name: string, then = name) {
  const posts: string[] = [];
  const problems: string[] = [];
  page.on("console", (m) => {
    if (/Content Security Policy|violates/i.test(m.text())) problems.push(m.text());
  });
  await page.route("**/*", (route) => {
    const post = route.request().method() === "POST";
    if (post) posts.push(route.request().postData() ?? "");
    const p = pages.find((x) => x.name === (post ? then : name)) as Recorded;
    return route.fulfill({
      status: p.status,
      contentType: "text/html; charset=utf-8",
      headers: { "content-security-policy": p.csp },
      body: p.body
        .replace("{{dsr.css}}", () => css("dsr"))
        .replace("{{legal.css}}", () => css("legal")),
    });
  });
  await page.goto(`/p/v1/legal/${name}`);
  return { posts, problems };
}

for (const { name } of pages)
  test(`${name}: one heading, no sideways scroll, nothing refused`, async ({ page }) => {
    const { problems } = await open(page, name);
    await expect(page.getByRole("heading", { level: 1 })).toHaveCount(1);
    if (name === "document") await page.locator("summary").click();
    for (const colorScheme of ["light", "dark"] as const)
      for (const width of [390, 1280]) {
        await page.emulateMedia({ colorScheme, reducedMotion: "reduce" });
        await page.setViewportSize({ width, height: 860 });
        const box = await page.locator("main").boundingBox();
        expect((box?.x ?? 0) + (box?.width ?? 0)).toBeLessThanOrEqual(width);
        const wide = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
        expect(wide).toBeLessThanOrEqual(0);
        if (!SHOTS) continue;
        mkdirSync(OUT, { recursive: true });
        await page.screenshot({
          path: join(OUT, `${name}-${colorScheme}-${width}.png`),
          fullPage: true,
        });
      }
    expect(problems).toEqual([]);
  });

test("a wrong address and an empty objection are marked at their field", async ({ page }) => {
  await open(page, "subscribe-invalid");
  await expect(page.getByLabel("Email address")).toHaveAccessibleDescription(/Enter an email/);
  await expect(page.getByLabel("Email address")).toHaveValue("nope");
  await page.unroute("**/*");
  await open(page, "objection-empty");
  await expect(page.getByLabel("Your objection")).toHaveAccessibleDescription(/what you object to/);
  await expect(page.getByLabel("Your name and company")).toHaveValue("Max");
});

test("the forms are sent without JavaScript, and nobody sees the robots' field", async ({
  page,
}) => {
  const { posts } = await open(page, "subscribe", "subscribed");
  await expect(page.locator("[name=website]")).not.toBeInViewport();
  await page.getByLabel("Email address").fill("eva@example.com");
  await page.getByLabel("Email address").press("Enter");
  await expect(page.getByRole("heading", { name: "Check your email" })).toBeVisible();
  expect(posts).toEqual(["email=eva%40example.com&website="]);
});

test("the pages around a German list are German", async ({ page }) => {
  await open(page, "german");
  await expect(page.getByText("Versionen")).toBeVisible();
  await page.unroute("**/*");
  await open(page, "subscribe-german");
  await expect(page.getByRole("button", { name: "Abonnieren" })).toBeVisible();
});
