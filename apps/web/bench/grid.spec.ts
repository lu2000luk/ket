// UP11: DataGrid 100k rows. Timing harness, deferred.
//   pnpm --filter web bench:grid   (BENCH_SMOKE=1 for a tiny proof-of-run)
// Bars: scroll p95 frame <= 16.7 ms, <= 60 DOM rows mounted, JS heap <= 150 MB.
import { expect, test } from "@playwright/test";

const SMOKE = !!process.env.BENCH_SMOKE;

test("grid 100k scroll", async ({ page }) => {
  await page.goto("/grid.html");
  await page.waitForSelector("#scroller tr[aria-rowindex]");
  const r = await page.evaluate(
    async (steps) => {
      const s = document.getElementById("scroller") as HTMLElement;
      const frames: number[] = [];
      let last = performance.now();
      for (let i = 0; i < steps; i++) {
        s.scrollTop += 900;
        await new Promise((res) => requestAnimationFrame(res));
        const n = performance.now();
        frames.push(n - last);
        last = n;
      }
      frames.sort((a, b) => a - b);
      const mem = (performance as unknown as { memory: { usedJSHeapSize: number } }).memory;
      return {
        p95: frames[Math.ceil(frames.length * 0.95) - 1],
        mounted: document.querySelectorAll("#scroller tr[aria-rowindex]").length,
        heapMB: mem.usedJSHeapSize / 1048576,
      };
    },
    SMOKE ? 10 : 300,
  );
  console.log(
    `RESULT grid100k p95=${r.p95.toFixed(1)}ms mounted=${r.mounted} heap=${r.heapMB.toFixed(0)}MB (bars 16.7ms/60/150MB)`,
  );
  expect(r.mounted).toBeLessThanOrEqual(60);
});
