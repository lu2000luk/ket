// S-UI1 / UP9. Timing harness, deferred (owner: no timing runs yet).
//   pnpm --filter web bench:charts              unthrottled, 5 repeats, asserts the bars
//   BENCH_CPU=4 pnpm --filter web bench:charts  "mid-tier" profile (reported, not asserted)
//   BENCH_SMOKE=1 ...                           one repeat, proves the harness runs
// Bars (08 §2.2): ts10x2k <=16ms, line100k <=50ms, zoom100k p95 <=16.7ms, scatter20k <=100ms,
// multiples24x500 <=60ms total, points1m (1M source points downsampled by the app, then drawn; uPlot only, #99)
// <=50ms. "JS gz added" is measured by `pnpm --filter web bench:sizes`.
import { expect, test } from "@playwright/test";

type Run = (l: string, s: string) => Promise<{ ms: number[]; ok: boolean }>;
const SMOKE = !!process.env.BENCH_SMOKE;
const REPEATS = SMOKE ? 1 : 5;
const CPU = Number(process.env.BENCH_CPU ?? 1);
const BARS = {
  ts10x2k: 16,
  line100k: 50,
  zoom100k: 16.7,
  scatter20k: 100,
  multiples24x500: 60,
  points1m: 50,
} as const;
const LIBS = ["uplot", "echarts", "tanstack"] as const;

const median = (a: number[]) => [...a].sort((x, y) => x - y)[Math.floor(a.length / 2)];
const p95 = (a: number[]) => [...a].sort((x, y) => x - y)[Math.ceil(a.length * 0.95) - 1];

for (const sc of Object.keys(BARS) as (keyof typeof BARS)[]) {
  for (const lib of sc === "points1m" ? (["uplot"] as const) : LIBS) {
    test(`${sc} ${lib} cpu x${CPU}`, async ({ page }) => {
      await page.goto("/index.html");
      if (CPU > 1) {
        const cdp = await page.context().newCDPSession(page);
        await cdp.send("Emulation.setCPUThrottlingRate", { rate: CPU });
      }
      const runs: number[] = [];
      for (let i = 0; i < REPEATS; i++) {
        const r = await page.evaluate(
          ([l, s]) => (window as unknown as { __run: Run }).__run(l, s),
          [lib, sc],
        );
        expect(r.ok, "canvas rendered").toBe(true);
        runs.push(sc === "zoom100k" ? p95(r.ms) : r.ms[0]);
      }
      const v = median(runs);
      console.log(
        `RESULT ${sc} ${lib} cpu${CPU} median=${v.toFixed(1)}ms bar=${BARS[sc]} ${v <= BARS[sc] ? "PASS" : "FAIL"}`,
      );
      if (!SMOKE && CPU === 1) expect.soft(v).toBeLessThanOrEqual(BARS[sc]);
    });
  }
}
