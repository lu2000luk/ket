import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
// @ts-expect-error a plain node script without types
import { easing, SPRINGS, settle, spring, TOKENS, withSprings } from "../scripts/springs.mjs";

const stops = (name: string): number[] =>
  easing(SPRINGS[name]).slice("linear(".length, -1).split(", ").map(Number);

it("tokens.css holds the generated springs", () => {
  const css = readFileSync(TOKENS, "utf8").replace(/\r\n/g, "\n");
  expect(withSprings(css), "run `node packages/ui/scripts/springs.mjs`").toBe(css);
});

it("springs start at rest, end on the target and overshoot only with bounce", () => {
  for (const name of Object.keys(SPRINGS)) {
    const s = stops(name);
    expect([s[0], s.at(-1)]).toEqual([0, 1]);
    expect(Math.abs(spring(SPRINGS[name], settle(SPRINGS[name]) / 1000) - 1)).toBeLessThan(0.001);
  }
  expect(Math.max(...stops("gentle"))).toBe(1);
  expect(Math.max(...stops("snappy"))).toBeGreaterThan(1);
  // a 0.6 damping ratio overshoots by exp(-πζ/√(1-ζ²)) = 9.5 %
  expect(Math.max(...stops("bouncy"))).toBeCloseTo(1.095, 2);
});
