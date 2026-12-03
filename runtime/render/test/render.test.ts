// Goldens of the render pipeline for every insight kind and viz (15 §11): the SVG has the requested size, the theme's
// background and the labels the chart must show; the table is the shaper's. PNG/PDF goldens wait for their
// dependencies (src/render.ts).
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import * as fx from "../../../packages/chart-render/test/fixtures.ts";
import { bundleRender, OUT } from "../build.ts";
import { render } from "../src/render.ts";

const svgOf = (o: { svg?: string | null }) => {
  expect(o.svg).toMatch(/^<svg[^>]*width="(\d+)"/);
  return o.svg as string;
};

const LABELS: Record<string, string[]> = {
  trends: ["pageview · Chrome", "pageview · Chrome (previous)", "Jan 1, 2026"],
  funnel: ["1. signup", "2. purchase"],
  funnelTtc: ["0ms", "1m 0s"],
  retention: ["Period 0", "Period 2"],
  stickiness: [">1</text>", ">3</text>"],
  lifecycle: ["New", "Dormant"],
  paths: ["home", "pricing"],
  correlation: ["viewed_docs"],
  timeHeatmap: ["Mon", "16:00"],
};

describe("render", () => {
  it("draws every kind at the requested size with its labels", () => {
    for (const [name, result] of Object.entries(fx.ALL)) {
      const out = render({
        source: "insight",
        result,
        width: 800,
        height: 400,
        timezone: "UTC",
        locale: "en-US",
      });
      const svg = svgOf(out);
      expect(svg, name).toContain('width="800"');
      expect(svg, name).toContain('height="400"');
      for (const l of LABELS[name]) expect(svg, `${name}: ${l}`).toContain(l);
      expect(out.table?.rows.length, name).toBeGreaterThan(0);
    }
  });

  it("every trends viz draws; table draws nothing", () => {
    for (const type of [
      "line",
      "area",
      "bar",
      "stacked",
      "number",
      "pie",
      "donut",
      "treemap",
      "gauge",
      "bar_list",
    ])
      expect(
        svgOf(render({ source: "insight", result: fx.trends, viz: { type }, want: ["svg"] })),
        type,
      ).toContain("<svg");
    expect(render({ source: "insight", result: fx.trends, viz: { type: "table" } }).svg).toBeNull();
  });

  it("SQL results: the chart's series, every SQL viz", () => {
    const out = render({
      source: "sql",
      result: fx.sql,
      viz: { type: "bar", x: "day", y: ["n"], split: "browser" },
    });
    expect(out.table?.columns.map((c) => c.name)).toEqual(["day", "Chrome", "=HYPERLINK()"]);
    expect(svgOf(out)).toContain("Chrome");
    for (const type of [
      "line",
      "area",
      "bar_list",
      "pie",
      "donut",
      "number",
      "gauge",
      "heatmap",
      "treemap",
      "scatter",
    ])
      expect(
        render({
          source: "sql",
          result: fx.sql,
          viz: { type, x: "day", y: ["n"] } as never,
          want: ["svg"],
        }).svg,
        type,
      ).toContain("<svg");
  });

  it("light and dark themes paint different backgrounds; size is clamped", () => {
    const light = svgOf(render({ source: "insight", result: fx.funnel, want: ["svg"] }));
    const dark = svgOf(
      render({ source: "insight", result: fx.funnel, theme: "dark", want: ["svg"] }),
    );
    expect(light).not.toBe(dark);
    expect(light).toContain('width="960"');
    expect(
      svgOf(render({ source: "insight", result: fx.funnel, width: 99_999, want: ["svg"] })),
    ).toContain('width="4096"');
  });

  it("rejects input without a source", () => {
    expect(() => render({ result: fx.funnel } as never)).toThrow(/source/);
  });

  it("render.js is up to date with src (run `pnpm --filter @ket/render build`)", async () => {
    expect(readFileSync(OUT, "utf8")).toBe(await bundleRender());
  });
});
