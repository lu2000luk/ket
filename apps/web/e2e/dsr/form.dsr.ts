// The hosted page with JavaScript switched off and on, and the widget in a customer's app under a strict CSP
// (roadmap #275). The Ket host replays the real server's recorded answers (serve.mjs); a post it has no recording for
// fails the test.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { type Browser, expect, type Page, test } from "@playwright/test";

const FORM = "/p/v1/dsr/acme/app/privacy";
const SHOTS = process.env.DSR_SHOTS === "1";
const OUT = join(import.meta.dirname, "../shots/dsr-form");

const ket = (baseURL: string | undefined) => (baseURL as string).replace("localhost", "127.0.0.1");

/** CSP refusals and script errors of the page. */
function problems(page: Page) {
  const seen: string[] = [];
  page.on("console", (m) => {
    if (/Content Security Policy/i.test(m.text())) seen.push(m.text());
  });
  page.on("pageerror", (e) => seen.push(`pageerror ${e.message}`));
  return seen;
}

async function shot(page: Page, name: string) {
  if (!SHOTS) return;
  mkdirSync(OUT, { recursive: true });
  for (const colorScheme of ["light", "dark"] as const)
    for (const width of [1280, 768]) {
      await page.emulateMedia({ colorScheme, reducedMotion: "reduce" });
      await page.setViewportSize({ width, height: 900 });
      await page.waitForTimeout(150);
      await page.screenshot({
        path: join(OUT, `${name}-${colorScheme}-${width}.png`),
        fullPage: true,
      });
    }
  await page.emulateMedia({ colorScheme: "light", reducedMotion: null });
}

test("without JavaScript: the form shows its errors, is sent, confirmed and answered", async ({
  browser,
  baseURL,
}) => {
  const context = await (browser as Browser).newContext({
    javaScriptEnabled: false,
    baseURL: ket(baseURL),
  });
  const page = await context.newPage();
  const seen = problems(page);
  await page.goto(FORM);
  await expect(page.getByRole("heading", { level: 1 })).toHaveText("Your data at Acme");
  await expect(page.getByLabel("Where do you live?")).toHaveValue("gdpr");
  await shot(page, "page");

  // the choices decide what is asked, with CSS alone
  await expect(page.getByText("Do not sell or share")).toBeHidden();
  await page.getByLabel("Where do you live?").selectOption("ccpa");
  await expect(page.getByText("Do not sell or share")).toBeVisible();
  await page.getByLabel("Where do you live?").selectOption("gdpr");
  await expect(page.getByLabel("What is wrong")).toBeHidden();
  await page.getByLabel("Correct my data").check();
  await expect(page.getByLabel("What is wrong")).toBeVisible();
  await expect(page.getByLabel("Proof of identity")).toBeHidden();
  await page.getByLabel("Delete my data").check();
  await expect(page.getByLabel("Proof of identity")).toBeVisible();
  await shot(page, "page-erase");

  await page.goto(FORM);
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page).toHaveTitle("Check your answers: Your data at Acme");
  await expect(page.getByRole("alert").getByRole("link")).toHaveCount(2);
  await shot(page, "page-errors");
  await page
    .getByRole("alert")
    .getByRole("link", { name: /Email address/ })
    .click();
  await expect(page).toHaveURL(/#f-email$/);

  await page.getByLabel("Get a copy of my data").check();
  await page.getByLabel("Email address").fill("nobody@example.com");
  // the recording typed something into a hidden field too: without JavaScript it is sent and ignored
  await page.getByLabel("Correct my data").check();
  await page.getByLabel("What is wrong").fill("typed for another type");
  await page.getByLabel("Get a copy of my data").check();
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page).toHaveURL(/step=sent/);
  await expect(page.getByText("Check your email")).toBeVisible();
  await shot(page, "page-sent");
  await page.getByRole("button", { name: "Send it again" }).click();
  await expect(page.getByText("We sent it again.")).toBeVisible();

  await page.goto("/p/v1/dsr/verify/token1");
  await shot(page, "page-verify");
  await page.getByRole("button", { name: "Confirm" }).click();
  await expect(page.getByText("We received your request.")).toBeVisible();
  await shot(page, "page-status");

  await page.goto("/p/v1/dsr/status/token2");
  await page.getByLabel("Your answer").fill("The first one");
  await shot(page, "page-question");
  await page.getByRole("button", { name: "Send answer" }).click();
  await expect(page.getByText("We received your answer.")).toBeVisible();

  await page.goto(`${FORM}?lang=de`);
  await expect(page.getByRole("button", { name: "Anfrage senden" })).toBeVisible();
  await expect(page.getByLabel("Correct my data")).toBeAttached();
  await page.getByRole("link", { name: "English" }).click();
  await expect(page.getByRole("button", { name: "Send request" })).toBeVisible();
  expect(seen).toEqual([]);

  const posts = (await (await page.request.get("/__posts")).json()) as { origin: string }[];
  expect(posts.length).toBeGreaterThan(4);
  expect(posts.every((p) => p.origin === ket(baseURL))).toBe(true);
  await context.close();
});

test("with JavaScript the page checks before it sends, and a phone has no sideways scroll", async ({
  page,
  baseURL,
}) => {
  const seen = problems(page);
  await page.setViewportSize({ width: 360, height: 740 });
  await page.goto(ket(baseURL) + FORM);
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page.getByRole("alert").getByRole("link")).toHaveCount(2);
  await expect(page).toHaveTitle("Your data at Acme");
  await page.getByLabel("Email address").fill("nobody@example.com");
  await expect(page.locator("#e-email")).toHaveCount(0);
  await page.getByLabel("Delete my data").check();
  await page.getByLabel("Proof of identity").setInputFiles({
    name: "a.html",
    mimeType: "text/html",
    buffer: Buffer.from("<p>"),
  });
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page.locator("#e-proof")).toHaveText("Upload a PDF or an image.");
  expect(
    await page.evaluate(() => document.documentElement.scrollWidth - innerWidth),
  ).toBeLessThanOrEqual(0);
  expect(seen).toEqual([]);
});

test("the widget sends a request for a signed-in user under a strict CSP", async ({
  page,
  baseURL,
}) => {
  const seen = problems(page);
  await page.goto("/?in");
  await expect(page.getByRole("heading", { name: "Your data at Acme" })).toBeVisible();
  await expect(page.getByLabel("Email address (optional)")).toBeVisible();
  await shot(page, "widget");
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page.getByRole("alert").getByRole("link")).toHaveCount(1);
  await shot(page, "widget-errors");
  await page.getByLabel("Get a copy of my data").check();
  await page.getByRole("button", { name: "Send request" }).click();
  await expect(page.getByText("We received your request.")).toBeVisible();
  await expect(page.getByRole("link", { name: "Follow your request" })).toBeVisible();
  await shot(page, "widget-done");
  const posts = (await (await page.request.get(`${ket(baseURL)}/__posts`)).json()) as {
    path: string;
    origin: string;
    body: string;
  }[];
  const last = posts.at(-1);
  expect(last?.path).toBe(`${FORM}/submit`);
  expect(last?.origin).toBe(baseURL);
  expect(last?.body).toMatch(/name="user_token"\r\n\r\nfake-user-token/);
  expect(last?.body).toMatch(/name="source"\r\n\r\nwidget/);
  expect(seen).toEqual([]);
});

test("the button's dialog traps focus, closes with Escape and gives focus back", async ({
  page,
}) => {
  const seen = problems(page);
  await page.goto("/?dialog");
  const open = page.getByRole("button", { name: "Privacy request" });
  await open.click();
  const dialog = page.getByRole("dialog", { name: "Your data at Acme" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByLabel("Email address")).toBeVisible();
  await shot(page, "dialog");
  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await expect(open).toBeFocused();
  // what was typed stays until it is sent; a click beside the dialog does not lose it
  await open.click();
  await dialog.getByLabel("Email address").fill("a@example.com");
  await page.mouse.click(5, 5);
  await expect(dialog.getByLabel("Email address")).toHaveValue("a@example.com");
  await dialog.getByRole("button", { name: "Close" }).click();
  await expect(dialog).toBeHidden();
  expect(seen).toEqual([]);
});

test("the snippets: script, link with a dialog, frame", async ({ page }) => {
  const seen = problems(page);
  await page.goto("/script");
  await expect(page.getByRole("button", { name: "Send request" })).toBeVisible();
  await page.goto("/link");
  await page.getByRole("link", { name: "Privacy request" }).click();
  await expect(page.getByRole("dialog")).toBeVisible();
  await expect(page).toHaveURL(/\/link$/);
  await page.goto("/frame");
  await expect(
    page.frameLocator("iframe").getByRole("button", { name: "Send request" }),
  ).toBeVisible();
  expect(seen).toEqual([]);
});
