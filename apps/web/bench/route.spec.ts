// UP7 (route change, cached data: p75 <= 100 ms) and a cold-load TBT/LCP probe of the dashboard shell (UP6
// stand-in; the Lighthouse CI TTI run is a later step). Timing harness, never run by agents:
//   pnpm --filter web build && pnpm --filter web bench:route   (BENCH_SMOKE=1: 2 navigations)
//   BENCH_CPU=4 ... for the 4x "weak laptop" profile.
// /api/v1 is answered in the browser (e2e/api-fixture.ts): the numbers are the SPA's, not the server's.
import { expect, test } from "@playwright/test";
import { mockApi } from "../e2e/api-fixture";

const SMOKE = !!process.env.BENCH_SMOKE;
const CPU = Number(process.env.BENCH_CPU ?? 1);
test.use({ baseURL: "http://127.0.0.1:19402" });

test("route change p75 and cold-load TBT", async ({ page }) => {
  if (CPU > 1)
    await (await page.context().newCDPSession(page)).send("Emulation.setCPUThrottlingRate", {
      rate: CPU,
    });
  await mockApi(page);
  await page.addInitScript(() => {
    const w = window as unknown as { __tbt: number; __lcp: number };
    w.__tbt = 0;
    w.__lcp = 0;
    new PerformanceObserver((l) => {
      for (const e of l.getEntries()) w.__tbt += Math.max(0, e.duration - 50);
    }).observe({ type: "longtask", buffered: true });
    new PerformanceObserver((l) => {
      w.__lcp = l.getEntries().at(-1)?.startTime ?? 0;
    }).observe({ type: "largest-contentful-paint", buffered: true });
  });
  await page.goto("/acme/app/production");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText("Production overview");
  const cold = await page.evaluate(() => {
    const w = window as unknown as { __tbt: number; __lcp: number };
    return { tbt: w.__tbt, lcp: w.__lcp };
  });
  const times: number[] = [];
  // sidebar link → text that proves the new route painted
  const hops: [string, string][] = [
    ["Flags", "Flags is not available yet"],
    ["Overview", "Production overview"],
  ];
  for (let i = 0; i < (SMOKE ? 2 : 20); i++) {
    const [link, text] = hops[i % 2];
    const ms = await page.evaluate(
      ([l, want]) =>
        new Promise<number>((res) => {
          const t0 = performance.now();
          const main = document.getElementById("main") as HTMLElement;
          new MutationObserver((_m, o) => {
            if (main.textContent?.includes(want)) {
              requestAnimationFrame(() => res(performance.now() - t0));
              o.disconnect();
            }
          }).observe(main, { childList: true, subtree: true, characterData: true });
          [...document.querySelectorAll("nav a")]
            .find((a) => a.textContent === l)
            ?.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
        }),
      [link, text],
    );
    times.push(ms);
  }
  times.sort((a, b) => a - b);
  const p75 = times[Math.ceil(times.length * 0.75) - 1];
  console.log(
    `RESULT route p75=${p75.toFixed(1)}ms (bar 100) cold tbt=${cold.tbt.toFixed(0)}ms (bar 200) lcp=${cold.lcp.toFixed(0)}ms cpu${CPU}`,
  );
});
