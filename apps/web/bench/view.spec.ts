// UP16 (08 §2.12, 15 §5.8): a warm view paints every above-the-fold tile <= 1.0 s p95 after navigation. Timing
// harness, never run by agents (owner rule), run by CI/owner:
//   pnpm --filter web build && pnpm --filter web bench:view   (BENCH_SMOKE=1: 2 navigations; BENCH_CPU=4: weak laptop)
// The first visit warms the caches; each measured navigation leaves the Overview and comes back, timing from the
// click until every `[data-tile]` in the viewport has no busy (`aria-busy`) skeleton. /api/v1 is answered in the
// browser (e2e/api-fixture.ts), so the numbers are the SPA's; against a live install the batched `dashboards.run`
// and its warm cache are in the path too.
import { expect, test } from "@playwright/test";
import { mockApi } from "../e2e/api-fixture";

const SMOKE = !!process.env.BENCH_SMOKE;
const CPU = Number(process.env.BENCH_CPU ?? 1);
test.use({ baseURL: "http://127.0.0.1:19402" });

test("warm view: above-the-fold tiles painted p95", async ({ page }) => {
  if (CPU > 1)
    await (await page.context().newCDPSession(page)).send("Emulation.setCPUThrottlingRate", {
      rate: CPU,
    });
  await mockApi(page);
  await page.goto("/acme/app/production");
  await expect(page.locator("[data-tile]").first()).toBeVisible();
  await expect(page.locator("[data-tile] [aria-busy='true']")).toHaveCount(0);

  const times: number[] = [];
  const hops = SMOKE ? 2 : 40;
  for (let i = 0; i < hops; i++) {
    await page
      .locator("nav a", { hasText: /^Flags$/ })
      .first()
      .click();
    await expect(page.locator("[data-tile]")).toHaveCount(0);
    const ms = await page.evaluate(
      () =>
        new Promise<number>((res) => {
          const t0 = performance.now();
          const painted = () => {
            const vh = window.innerHeight;
            const above = [...document.querySelectorAll<HTMLElement>("[data-tile]")].filter(
              (el) => {
                const r = el.getBoundingClientRect();
                return r.top < vh && r.bottom > 0;
              },
            );
            return above.length > 0 && above.every((el) => !el.querySelector("[aria-busy='true']"));
          };
          const main = document.getElementById("main") as HTMLElement;
          const o = new MutationObserver(() => {
            if (!painted()) return;
            o.disconnect();
            requestAnimationFrame(() => res(performance.now() - t0));
          });
          o.observe(main, {
            childList: true,
            subtree: true,
            attributes: true,
            characterData: true,
          });
          [...document.querySelectorAll("nav a")]
            .find((a) => a.textContent === "Overview")
            ?.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
        }),
    );
    times.push(ms);
  }
  times.sort((a, b) => a - b);
  const p95 = times[Math.ceil(times.length * 0.95) - 1];
  console.log(
    `RESULT UP16 warm view p95=${p95.toFixed(1)}ms (bar 1000) n=${times.length} cpu${CPU}`,
  );
  expect(p95).toBeLessThanOrEqual(1000);
});
