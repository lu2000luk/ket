// S-UI1 harness page: window.__run(lib, scenario) -> { ms[], ok }. Driven by charts.spec.ts.
// `points1m` (#99, UP9): 1M source points through the app's own data contract (src/components/charts/data.ts:
// LTTB + min/max to 2 × width) and then uPlot, timed end to end.
import { downsample, pointsBudget } from "../src/components/charts/data";

export type Lib = "uplot" | "echarts" | "tanstack";
export type Scenario =
  | "ts10x2k"
  | "line100k"
  | "zoom100k"
  | "scatter20k"
  | "multiples24x500"
  | "points1m";

type Series = { xs: number[]; ys: number[][] };
type Chart = { zoom(min: number, max: number): void; canvas(): HTMLCanvasElement | null };
type Adapter = (el: HTMLElement, d: Series, kind: "line" | "scatter") => Promise<Chart>;

function series(n: number, k: number, seed = 1): Series {
  let s = seed;
  const rnd = () => {
    s = (s * 1664525 + 1013904223) >>> 0;
    return s / 2 ** 32 - 0.5;
  };
  const xs = Array.from({ length: n }, (_, i) => i);
  const ys = Array.from({ length: k }, () => {
    let v = 0;
    return xs.map(() => (v += rnd()));
  });
  return { xs, ys };
}

const adapters: Record<Lib, Adapter> = {
  async uplot(el, d, kind) {
    const { default: uPlot } = await import("uplot");
    const u = new uPlot(
      {
        width: 800,
        height: 300,
        scales: { x: { time: false } },
        series: [
          {},
          ...d.ys.map((_, i) => ({
            stroke: `hsl(${i * 36} 70% 45%)`,
            ...(kind === "scatter" ? { paths: () => null, points: { show: true, size: 3 } } : {}),
          })),
        ],
      },
      [d.xs, ...d.ys] as never,
      el,
    );
    return {
      zoom: (a, b) => u.setScale("x", { min: a, max: b }),
      canvas: () => u.root.querySelector("canvas"),
    };
  },
  async echarts(el, d, kind) {
    const e = await import("echarts/core");
    const { LineChart, ScatterChart } = await import("echarts/charts");
    const { GridComponent } = await import("echarts/components");
    const { CanvasRenderer } = await import("echarts/renderers");
    e.use([LineChart, ScatterChart, GridComponent, CanvasRenderer]);
    const c = e.init(el, undefined, { width: 800, height: 300, renderer: "canvas" });
    c.setOption({
      animation: false,
      xAxis: { type: "value" },
      yAxis: { type: "value" },
      series: d.ys.map((ys) => ({
        type: kind,
        large: true,
        showSymbol: false,
        data: d.xs.map((x, i) => [x, ys[i]]),
      })),
    });
    c.getZr().flush();
    return {
      zoom(min, max) {
        c.setOption({ xAxis: { min, max } });
        c.getZr().flush();
      },
      canvas: () => el.querySelector("canvas"),
    };
  },
  async tanstack(el, d, kind) {
    const { defineChart, lineY, dot } = await import("@tanstack/charts");
    const { scaleLinear } = await import("@tanstack/charts/scales/linear");
    const { mountCanvasChart } = await import("@tanstack/charts/canvas");
    const opts = (domain?: [number, number]) =>
      ({
        definition: defineChart({
          marks: d.ys.map((ys) => {
            const rows = d.xs.map((x, i) => ({ x, y: ys[i] }));
            return kind === "line"
              ? lineY(rows, { x: "x", y: "y" })
              : dot(rows, { x: "x", y: "y" });
          }),
          scales: {
            x: { scale: () => (domain ? scaleLinear().domain(domain) : scaleLinear()) },
            y: { scale: scaleLinear },
          },
        } as never),
        height: 300,
        width: 800,
        ariaLabel: "bench",
      }) as never;
    const host = mountCanvasChart(el, opts());
    return { zoom: (a, b) => host.update(opts([a, b])), canvas: () => el.querySelector("canvas") };
  },
};

// Forces the deferred canvas work to finish so the timing covers real painting.
function flush(c: HTMLCanvasElement | null): boolean {
  const ctx = c?.getContext("2d");
  if (!c || !ctx) return false;
  ctx.getImageData(0, 0, 1, 1);
  return true;
}

async function run(lib: Lib, sc: Scenario): Promise<{ ms: number[]; ok: boolean }> {
  const root = document.getElementById("root") as HTMLElement;
  root.replaceChildren();
  const mk = () => root.appendChild(document.createElement("div"));
  const adapter = adapters[lib];
  // Warm the dynamic import so the lib's parse cost is not counted as render time.
  await adapter(mk(), series(10, 1), "line");
  root.replaceChildren();
  if (sc === "points1m") {
    const d = series(1_000_000, 1);
    const t0 = performance.now();
    const { cols } = downsample({ xs: d.xs, ys: d.ys, labels: ["a"] }, pointsBudget(800, 1));
    const c = await adapter(mk(), { xs: cols.xs, ys: cols.ys as number[][] }, "line");
    const ok = flush(c.canvas()) && cols.xs.length <= 1600 + 2;
    return { ms: [performance.now() - t0], ok };
  }
  if (sc === "zoom100k") {
    const c = await adapter(mk(), series(100_000, 1), "line");
    const ok = flush(c.canvas());
    const ms: number[] = [];
    for (let i = 0; i < 60; i++) {
      const t0 = performance.now();
      c.zoom(i * 500, 100_000 - i * 500);
      await Promise.resolve(); // uPlot commits setScale in a microtask
      flush(c.canvas());
      ms.push(performance.now() - t0);
      await new Promise((r) => requestAnimationFrame(r));
    }
    return { ms, ok };
  }
  const cfg = {
    ts10x2k: [1, 2000, 10, "line"],
    line100k: [1, 100_000, 1, "line"],
    scatter20k: [1, 20_000, 1, "scatter"],
    multiples24x500: [24, 500, 1, "line"],
  } as const;
  const [charts, n, k, kind] = cfg[sc];
  const data = Array.from({ length: charts }, (_, i) => series(n, k, i + 1));
  const t0 = performance.now();
  const cs = await Promise.all(data.map((d) => adapter(mk(), d, kind)));
  const ok = cs.map((c) => flush(c.canvas())).every(Boolean);
  return { ms: [performance.now() - t0], ok };
}

(window as unknown as { __run: typeof run }).__run = run;
