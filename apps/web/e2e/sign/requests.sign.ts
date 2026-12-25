// The pages where a customer asks for an agreement (22 §16, #428), replayed: requests.json holds what the server
// answered a browser without JavaScript (server/test/ket_web/legal_requests_test.exs). Here the forms are filled in as
// a person does, with and without JavaScript; what the browser posts must be what the server was tested with.
import { mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { type Browser, expect, type Page, test } from "@playwright/test";

type Exchange = {
  method: string;
  path: string;
  fields: Record<string, string> | null;
  status: number;
  location: string | null;
  csp: string | null;
  body: string;
};
const here = import.meta.dirname;
const css = readFileSync(join(here, "../../../../server/priv/static/legal/page.css"), "utf8");
const flows = JSON.parse(readFileSync(join(here, "requests.json"), "utf8")) as {
  name: string;
  exchanges: Exchange[];
}[];
const SHOTS = process.env.SIGN_SHOTS === "1";
const OUT = join(here, "../shots/requests");
const ORIGIN = "https://ket.example.com";

/** Answers the page's requests with the exchanges of flow `name`, in their order. */
async function replay(page: Page, name: string) {
  const left = structuredClone(flows.find((f) => f.name === name)?.exchanges) as Exchange[];
  const problems: string[] = [];
  page.on("console", (m) => {
    if (/Content Security Policy|violates/i.test(m.text())) problems.push(m.text());
  });
  page.on("pageerror", (e) => problems.push(e.message));
  await page.route("**/*", (route) => {
    const r = route.request();
    const url = r.url().replace(ORIGIN, "");
    if (url.startsWith("/p/v1/sign/"))
      return route.fulfill({ contentType: "text/html", body: "<h1>signature page</h1>" });
    const x = left[0];
    if (!x || x.method !== r.method() || x.path !== url) {
      if (!url.endsWith("/favicon.ico")) problems.push(`${r.method()} ${url}, not ${x?.path}`);
      return route.fulfill({ status: 404 });
    }
    left.shift();
    if (x.fields) {
      const sent = Object.fromEntries(new URLSearchParams(r.postData() ?? ""));
      // a textarea posts CRLF, and an unchecked box nothing
      for (const k in sent) sent[k] = sent[k].replaceAll("\r\n", "\n");
      expect.soft(sent, `${name} ${url}`).toEqual(x.fields);
    }
    return route.fulfill({
      status: x.status,
      headers: {
        "content-type": "text/html; charset=utf-8",
        ...(x.csp ? { "content-security-policy": x.csp } : {}),
        ...(x.location ? { location: x.location } : {}),
      },
      body: x.body.replace("{{page.css}}", css.trim()),
    });
  });
  return {
    /** opens the next recorded page that is not reached by a click: a mail's link */
    open: () => page.goto(left[0].path),
    done: () => {
      expect(problems).toEqual([]);
      expect(left.map((x) => `${x.method} ${x.path}`)).toEqual([]);
    },
  };
}

async function shot(page: Page, name: string) {
  const wide = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
  expect(wide, name).toBeLessThanOrEqual(0);
  if (!SHOTS) return;
  mkdirSync(OUT, { recursive: true });
  const size = page.viewportSize();
  for (const colorScheme of ["light", "dark"] as const)
    for (const width of [1280, 768, 390]) {
      await page.emulateMedia({ colorScheme });
      await page.setViewportSize({ width, height: 860 });
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
      await page.screenshot({
        path: join(OUT, `${name}-${colorScheme}-${width}.png`),
        fullPage: true,
      });
    }
  await page.emulateMedia({ colorScheme: null });
  if (size) await page.setViewportSize(size);
}

const heading = (page: Page, name: string) =>
  expect(page.getByRole("heading", { level: 1, name })).toBeVisible();
const press = (page: Page, name: string | RegExp) =>
  page.getByRole("button", { name, exact: typeof name === "string" }).click();

async function fill(page: Page, more: Record<string, string>) {
  const all = {
    "Registered company name": "Example GmbH",
    "Registered address": "Beispielweg 1\n10115 Berlin",
    "Registration number": "HRB 12345",
    "Company website": "example.com",
    "Full name": "Erika Muster",
    "Job title": "CEO",
    "Work email address": "erika@example.com",
    ...more,
  };
  for (const [label, value] of Object.entries(all)) await page.getByLabel(label).fill(value);
}

for (const javaScriptEnabled of [true, false])
  test.describe(javaScriptEnabled ? "with JavaScript" : "without JavaScript", () => {
    const start = async (browser: Browser, flow: string) => {
      const context = await browser.newContext({ javaScriptEnabled, baseURL: ORIGIN });
      const page = await context.newPage();
      return { page, r: await replay(page, flow) };
    };
    // pictures and measurements once
    const look = (page: Page, name: string) =>
      javaScriptEnabled ? shot(page, name) : Promise.resolve();

    test("request, mistakes, link, check, change, automatic approval, signed", async ({
      browser,
    }) => {
      const { page, r } = await start(browser, "auto");
      await r.open();
      await heading(page, "Request an agreement");
      await look(page, "form");
      // the hidden field for bots is out of reach
      await expect(page.getByLabel("Reply URL")).not.toBeInViewport();
      await fill(page, { "Registered company name": "", "Work email address": "erika" });
      // a country that is none cannot be chosen: the server's own check gets it
      await page.locator("[name=country]").evaluate((e) => {
        (e as HTMLSelectElement).add(new Option("X", "XX", true, true));
      });
      await press(page, "Continue");
      await look(page, "form-errors");
      // the list of mistakes leads to its field
      await page.locator(".summary").getByRole("link", { name: "Registered company name" }).click();
      await expect(page.getByLabel("Registered company name")).toBeFocused();
      await expect(page.getByLabel("Job title")).toHaveValue("CEO");
      await fill(page, {});
      await page.getByLabel("Country of registration").selectOption("DE");
      await press(page, "Continue");
      await heading(page, "Check your email");
      await look(page, "sent");

      await r.open();
      await heading(page, "Confirm your email address");
      await look(page, "verify");
      await press(page, "Confirm");
      await heading(page, "Check the document");
      await expect(page.getByRole("region")).toContainText("Example GmbH");
      await look(page, "check");
      await page.getByRole("link", { name: "Change your details" }).click();
      await look(page, "edit");
      await page.getByLabel("Job title").fill("CTO");
      await press(page, "Save");
      await expect(page.getByRole("region")).toContainText("CTO");
      await press(page, "Continue to signature");
      await heading(page, "signature page");

      await r.open();
      await heading(page, "Ready to sign");
      await look(page, "signing");
      await expect(page.getByRole("link", { name: "Open the document" })).toHaveAttribute(
        "href",
        `${ORIGIN}/p/v1/sign/TOKEN`,
      );
      await page.context().close();

      const signed = await start(browser, "signed");
      await signed.r.open();
      await heading(signed.page, "Signed by everybody");
      await look(signed.page, "signed");
      signed.r.done();
      await signed.page.context().close();
    });

    test("choice, domain refused, code, approval by a member", async ({ browser }) => {
      const { page, r } = await start(browser, "review");
      await r.open();
      await look(page, "pick");
      await press(page, "Continue");
      await fill(page, {
        "Registered company name": "Muster AG",
        "Work email address": "erika@other.example",
        "Purchase order": "PO 7",
      });
      await page.getByLabel("Country of registration").selectOption("DE");
      await page.getByLabel("We have more than 50 staff").check();
      await press(page, "Continue");
      await expect(page.locator(".summary")).toContainText("must be at example.com");
      await look(page, "domain-refused");
      await page.getByLabel("Work email address").fill("max@example.com");
      await press(page, "Continue");
      await heading(page, "Check your email");
      await look(page, "code");
      await page.getByLabel("Code").fill("111111");
      await press(page, "Continue");
      await expect(page.getByText("This code is wrong or has expired.")).toBeVisible();
      await look(page, "code-wrong");
      await page.getByLabel("Code").fill("123 456");
      await press(page, "Continue");
      await heading(page, "Check the document");
      await press(page, "Send to Acme Ltd");
      await heading(page, "Request sent");
      await look(page, "needs-review");
      await page.reload();
      await heading(page, "Preparing the document");
      await look(page, "approved");
      r.done();
      await page.context().close();
    });

    test("a rejection shows its reason", async ({ browser }) => {
      const { page, r } = await start(browser, "rejected");
      await r.open();
      await fill(page, {
        "Registered company name": "Muster AG",
        "Full name": "Ada",
        "Work email address": "ada@example.com",
        "Purchase order": "PO 7",
      });
      await page.getByLabel("Country of registration").selectOption("DE");
      await page.getByLabel("We have more than 50 staff").check();
      await press(page, "Continue");
      await page.getByLabel("Code").fill("123 456");
      await press(page, "Continue");
      await press(page, "Send to Acme Ltd");
      await heading(page, "Request sent");
      await page.reload();
      await heading(page, "Request not accepted");
      await expect(page.locator("strong")).toHaveText("no contract");
      await expect(page.getByRole("link", { name: "Start again" })).toBeVisible();
      await look(page, "rejected");
      r.done();
      await page.context().close();
    });

    test("sub-processor subscription and objection", async ({ browser }) => {
      const sub = await start(browser, "subscribe");
      await sub.r.open();
      await sub.page.locator("[name=email]").fill("eva@example.com");
      await sub.page.locator("form button").click();
      await sub.r.open();
      await sub.page.locator("form button").click();
      await heading(sub.page, "");
      sub.r.done();
      await sub.page.context().close();

      const { page, r } = await start(browser, "objection");
      await r.open();
      await page.locator("[name=text]").fill("The new host is outside the EU.");
      await page.locator("[name=name]").fill("Eva");
      await page.locator("form button").click();
      r.done();
      await page.context().close();
    });
  });
