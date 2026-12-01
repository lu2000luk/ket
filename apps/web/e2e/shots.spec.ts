// Screenshot harness (DESIGN.md "Process"): every route of shots.manifest.ts, rendered against the built SPA with
// the mocked API (@ket/api's mock server answering /api/v1 in the browser), in light and dark at 1280, 1024 and 768 px.
// PNGs land in e2e/shots/<area>/<name>-<theme>-<width>.png (gitignored) to be looked at, not compared. A shot fails
// (after its PNG is written) when the page scrolls sideways or a box clips its content (DESIGN.md "Screenshot harness").
//   pnpm --filter web build && pnpm --filter web shots                 every area
//   pnpm --filter web shots --grep @shell                              one area
import { join } from "node:path";
import { createMockServer, type MockHandlers } from "@ket/api/mock";
import { expect, type Page, test } from "@playwright/test";
import { ME, SHOTS, type Shot } from "./shots.manifest";

const OUT = join(import.meta.dirname, "shots");
const THEMES = ["light", "dark"] as const;
const WIDTHS = [1280, 1024, 768] as const;

/**
 * Horizontal overflow and clipping in the content: the page or <main> scrolling sideways, or a box with
 * `overflow: hidden | clip` whose content is wider than it (not an ellipsis, not a scroll pane, not sr-only).
 */
function overflowProblems(): string[] {
  const out: string[] = [];
  const name = (el: Element) => {
    const id = el.id ? `#${el.id}` : "";
    const slot = el.getAttribute("data-slot");
    const text = (el.textContent ?? "").trim().replace(/\s+/g, " ").slice(0, 40);
    return `<${el.tagName.toLowerCase()}${id}${slot ? ` data-slot=${slot}` : ""}> "${text}"`;
  };
  const doc = document.documentElement;
  if (doc.scrollWidth > doc.clientWidth + 1)
    out.push(`page scrolls sideways (${doc.scrollWidth} > ${doc.clientWidth})`);
  const main = document.querySelector("#main");
  if (main && main.scrollWidth > main.clientWidth + 1)
    out.push(`main scrolls sideways (${main.scrollWidth} > ${main.clientWidth})`);
  for (const el of document.querySelectorAll("#main *")) {
    if (!(el instanceof HTMLElement) || el.clientWidth <= 2) continue;
    // Monaco's own scroll layers are huge clipped boxes by design
    if (el.closest(".monaco-editor")) continue;
    if (el.scrollWidth <= el.clientWidth + 1) continue;
    const cs = getComputedStyle(el);
    if (cs.overflowX !== "hidden" && cs.overflowX !== "clip") continue;
    if (cs.textOverflow === "ellipsis") continue;
    // visually hidden (Base UI's slider input, sr-only text): nothing on screen to clip
    if (cs.clipPath === "inset(50%)" || el.matches(".sr-only")) continue;
    // Monaco's scroll panes clip on purpose and draw their own scrollbars (a scroll pane, not clipped content)
    if (el.matches(".monaco-scrollable-element")) continue;
    // a clipped child that itself truncates or scrolls is fine
    const kids = [...el.children].filter((k) => k instanceof HTMLElement) as HTMLElement[];
    if (
      kids.length > 0 &&
      kids.every((k) => {
        const kcs = getComputedStyle(k);
        return kcs.textOverflow === "ellipsis" || ["auto", "scroll"].includes(kcs.overflowX);
      })
    )
      continue;
    out.push(`${name(el)} clips ${el.scrollWidth - el.clientWidth}px`);
  }
  return out;
}

async function mock(page: Page, shot: Shot) {
  const server = createMockServer((shot.ops ?? {}) as MockHandlers);
  const json = (status: number, body: unknown) => ({
    status,
    contentType: "application/json",
    body: JSON.stringify(body),
  });
  await page.route("**/api/v1/**", async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    if (url.pathname === "/api/v1/instance")
      return route.fulfill(
        json(200, {
          version: "1.0.0",
          auth_methods: ["password"],
          setup_required: false,
          source_url: "https://example.com/ket",
        }),
      );
    if (url.pathname === "/api/v1/me") return route.fulfill(json(200, shot.me ?? ME));
    const sse = Object.entries(shot.sse ?? {}).find(([suffix]) => url.pathname.endsWith(suffix));
    if (sse) return route.fulfill({ status: 200, contentType: "text/event-stream", body: sse[1] });
    const fixed = shot.requests?.[`${req.method()} ${url.pathname.replace(/^\/api\/v1/, "")}`];
    if (fixed !== undefined) return route.fulfill(json(200, fixed));
    const res = await server.fetch(url.toString(), {
      method: req.method(),
      headers: req.headers(),
      body: req.method() === "GET" || req.method() === "HEAD" ? undefined : req.postData(),
    });
    return route.fulfill({
      status: res.status,
      headers: Object.fromEntries(res.headers),
      body: Buffer.from(await res.arrayBuffer()),
    });
  });
}

for (const shot of SHOTS) {
  for (const theme of THEMES) {
    for (const width of shot.widths ?? WIDTHS) {
      test(`${shot.area} ${shot.name} ${theme} ${width}`, { tag: `@${shot.area}` }, async ({
        page,
      }) => {
        await page.setViewportSize({ width, height: width >= 1024 ? 800 : 1024 });
        // reduced motion: no enter animations caught half-way; the theme follows the OS setting ("system")
        await page.emulateMedia({ colorScheme: theme, reducedMotion: "reduce" });
        await mock(page, shot);
        if (shot.storage)
          await page.addInitScript((entries) => {
            for (const [k, v] of Object.entries(entries)) localStorage.setItem(k, v);
          }, shot.storage);
        await page.goto(shot.route);
        await (shot.waitFor
          ? page.getByText(shot.waitFor).first()
          : page.getByRole("heading", { level: 1 }).first()
        ).waitFor();
        await page.waitForLoadState("networkidle");
        if (shot.click) {
          await page.getByRole("button", { name: shot.click, exact: true }).first().click();
          await page.getByRole("dialog").first().waitFor();
          await page.waitForLoadState("networkidle");
          const dlg = page.getByRole("dialog").first();
          for (const step of shot.steps ?? []) {
            if ("fill" in step)
              await dlg.getByRole("textbox", { name: step.fill }).fill(step.value);
            else
              await dlg
                .getByRole(step.role ?? "button", { name: step.click, exact: true })
                .first()
                .click();
            await page.waitForLoadState("networkidle");
          }
        }
        // skeletons gone (shaped placeholders carry aria-busy)
        await page
          .waitForFunction(() => !document.querySelector("[aria-busy=true]"), undefined, {
            timeout: 5_000,
          })
          .catch(() => {});
        for (const name of shot.clicks ?? [])
          await page.getByRole("button", { name, exact: true }).first().click();
        await page.evaluate(() => document.fonts.ready);
        // the page scrolls inside <main>: grow the viewport to its content so the PNG shows the whole page; a few
        // rounds, since a panel sized to the viewport (dvh) grows with it and pushes the content below further down
        // a dialog is fixed to the viewport: its shot keeps the window size
        for (let round = 0; round < 4 && !shot.click; round++) {
          const h = await page.evaluate(() => {
            const main = document.querySelector("#main");
            return main ? main.scrollHeight + (window.innerHeight - main.clientHeight) : 0;
          });
          if (h <= (page.viewportSize()?.height ?? 0)) break;
          await page.setViewportSize({ width, height: Math.min(h, 6000) });
          // the resize lays out asynchronously: shoot once <main> holds its content without scrolling
          await page
            .waitForFunction(
              () => {
                const main = document.querySelector("#main");
                return !main || main.scrollHeight <= main.clientHeight + 1;
              },
              undefined,
              { timeout: 3_000 },
            )
            .catch(() => {});
        }
        if (shot.play) {
          await shot.play(page);
          // let the hover rest and positioning settle (reduced motion: no transitions to wait for)
          await page.waitForTimeout(150);
        }
        await page.screenshot({
          path: join(OUT, shot.area, `${shot.name}-${theme}-${width}.png`),
          fullPage: !shot.click,
        });
        expect(
          await page.evaluate(overflowProblems),
          "horizontal overflow or clipped content",
        ).toEqual([]);
      });
    }
  }
}
