// Layout-shift assertion (DESIGN.md "Screenshot harness"): every route of shots.manifest.ts at 390 and 1440 px, with
// every API answer and font held back so the page shows its loading state first. The Layout Instability API records
// what moved without input, on a first visit and on a second one. A failure names each element and how far it went.
//   pnpm --filter web build && pnpm --filter web shift                 every route
//   pnpm --filter web shift --grep @shell                              one area
import { expect, type Page, test } from "@playwright/test";
import { mock } from "./mock-page";
import { SHOTS, type Shot } from "./shots.manifest";

const WIDTHS = [390, 1440] as const;
/** A first visit cannot know how many rows an answer has; it stays under Chrome's "good" 0.1. */
const MAX_FIRST = 0.1;
/** Any later visit knows (lib/held-heights.ts): under a tenth of "good" nothing a person would notice moved. */
const MAX_CLS = 0.01;

interface Shift {
  t: number;
  value: number;
  sources: string[];
}

function observe() {
  const w = window as unknown as { __shifts: Shift[] };
  w.__shifts = [];
  const path = (n: Node | null) => {
    const out: string[] = [];
    for (let e = n instanceof Element ? n : (n?.parentElement ?? null); e && out.length < 3; ) {
      const slot = e.getAttribute("data-slot");
      const cls = (e.getAttribute("class") ?? "").split(/\s+/).slice(0, 4).join(".");
      out.unshift(`${e.tagName.toLowerCase()}${slot ? `[${slot}]` : ""}${cls ? `.${cls}` : ""}`);
      e = e.parentElement;
    }
    return out.join(" > ");
  };
  const rect = (r: DOMRectReadOnly) =>
    `${Math.round(r.x)},${Math.round(r.y)} ${Math.round(r.width)}x${Math.round(r.height)}`;
  new PerformanceObserver((list) => {
    for (const e of list.getEntries() as unknown as {
      startTime: number;
      value: number;
      hadRecentInput: boolean;
      sources: { node: Node | null; previousRect: DOMRectReadOnly; currentRect: DOMRectReadOnly }[];
    }[]) {
      if (e.hadRecentInput) continue;
      w.__shifts.push({
        t: Math.round(e.startTime),
        value: e.value,
        sources: e.sources.map(
          (s) => `${path(s.node)}: ${rect(s.previousRect)} -> ${rect(s.currentRect)}`,
        ),
      });
    }
  }).observe({ type: "layout-shift", buffered: true });
}

/** 150-750 ms, fixed per path: answers arrive one after another, in the same order every run. */
const delay = (path: string) => {
  let h = 7;
  for (const c of path) h = (h * 31 + c.charCodeAt(0)) >>> 0;
  return 150 + (h % 5) * 150;
};

async function prepare(page: Page, shot: Shot, width: number) {
  await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
  await page.emulateMedia({ reducedMotion: "reduce" });
  await page.addInitScript(observe);
  await page.route(/\.woff2(\?|$)/, async (route) => {
    await new Promise((r) => setTimeout(r, 300));
    await route.continue();
  });
  await mock(page, shot, delay);
  if (shot.storage)
    await page.addInitScript((entries) => {
      for (const [k, v] of Object.entries(entries)) localStorage.setItem(k, v);
    }, shot.storage);
}

async function load(page: Page, shot: Shot): Promise<Shift[]> {
  await page.goto(shot.route);
  await (shot.waitFor
    ? page.getByText(shot.waitFor).first()
    : page.getByRole("heading", { level: 1 }).first()
  ).waitFor({ state: "attached" });
  await page
    .waitForFunction(() => !document.querySelector("[aria-busy=true]"), undefined, {
      timeout: 5_000,
    })
    .catch(() => {});
  // the slowest answer, and a query that starts after another one's
  await page.waitForTimeout(1_600);
  return page.evaluate(() => (window as unknown as { __shifts: Shift[] }).__shifts);
}

// one visit per route: the manifest's other entries of a route differ in what they open after the load
const routes = new Map<string, Shot>();
for (const shot of SHOTS) {
  const at = routes.get(shot.route);
  if (!at || ((at.click || at.play || at.clicks) && !(shot.click || shot.play || shot.clicks)))
    routes.set(shot.route, shot);
}

for (const shot of routes.values())
  for (const width of WIDTHS)
    test(`${shot.area} ${shot.name} ${width}`, { tag: `@${shot.area}` }, async ({ page }) => {
      await prepare(page, shot, width);
      for (const [when, max] of [
        ["first", MAX_FIRST],
        ["second", MAX_CLS],
      ] as const) {
        const shifts = await load(page, shot);
        const total = shifts.reduce((n, s) => n + s.value, 0);
        expect
          .soft(
            total > max
              ? shifts.map((s) => `${s.t} ms, ${s.value.toFixed(4)}\n  ${s.sources.join("\n  ")}`)
              : [],
            `${shot.route} moved by ${total.toFixed(4)} on the ${when} visit`,
          )
          .toEqual([]);
      }
    });
