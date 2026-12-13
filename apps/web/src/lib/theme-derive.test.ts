import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  clampGamut,
  contrast,
  DEFAULT_DARK,
  DEFAULT_LIGHT,
  derive,
  fromHex,
  type Lch,
  MIN_TEXT,
  MIN_UI,
  over,
  PRESETS,
  STATUS_TINT,
  SURFACES,
  type Triple,
  toHex,
} from "./theme-derive";

const TEXT = [
  "gray-900",
  "gray-1000",
  "brand-text",
  "success-foreground",
  "warning-foreground",
  "destructive-foreground",
  "info-foreground",
  "syntax-key",
  "syntax-string",
  "syntax-number",
  "syntax-boolean",
];
const UI = [
  "gray-600",
  "gray-700",
  "gray-800",
  "brand-ring",
  "success",
  "warning",
  "destructive",
  "info",
  ...Array.from({ length: 10 }, (_, i) => `chart-${i + 1}`),
];

/** every failing pair of one derivation, as readable strings */
function failures(t: Triple): string[] {
  const { tokens } = derive(t);
  const out: string[] = [];
  const check = (fg: string, bg: string, min: number) => {
    const r = contrast(tokens[fg], tokens[bg]);
    if (r < min - 1e-9) out.push(`${JSON.stringify(t)} ${fg} on ${bg}: ${r.toFixed(2)} < ${min}`);
  };
  for (const s of SURFACES) {
    for (const n of TEXT) check(n, s, MIN_TEXT);
    for (const n of UI) check(n, s, MIN_UI);
  }
  check("brand-foreground", "brand", MIN_TEXT);
  // text on tinted fills: status chips (bg-<status>/16) and --brand-subtle
  const onTint = (fg: string, fill: string, a: number) => {
    for (const s of SURFACES) {
      const r = contrast(tokens[fg], over(tokens[fill], a, tokens[s]));
      if (r < MIN_TEXT - 1e-9)
        out.push(`${JSON.stringify(t)} ${fg} on ${fill}/${a} over ${s}: ${r.toFixed(2)}`);
    }
  };
  for (const n of ["success", "warning", "destructive", "info"])
    onTint(`${n}-foreground`, n, STATUS_TINT);
  const dark = derive(t).dark;
  onTint("brand-text", dark ? "brand-ring" : "brand", dark ? 0.16 : 0.1);
  for (const [n, v] of Object.entries(tokens)) {
    const g = clampGamut(v);
    if (Math.abs(g[1] - v[1]) > 1e-6) out.push(`${JSON.stringify(t)} ${n} out of gamut`);
  }
  return out;
}

const range = (from: number, to: number, n: number) =>
  Array.from({ length: n }, (_, i) => from + ((to - from) * i) / (n - 1));

describe("theme derivation (DESIGN.md Color → Derivation)", () => {
  it("holds text ≥ 4.5:1 and UI ≥ 3:1 across the background and contrast range", () => {
    const bad: string[] = [];
    for (const l of range(0, 1, 11))
      for (const h of range(0, 300, 6))
        for (const c of [0, 0.02, 0.1])
          for (const contrast of [0, 15, 30, 60, 100])
            bad.push(
              ...failures({ background: [l, c, h], accent: DEFAULT_LIGHT.accent, contrast }),
            );
    expect(bad.slice(0, 10)).toEqual([]);
  });

  it("holds them across the accent range", () => {
    const bad: string[] = [];
    const bgs: Lch[] = [
      [0, 0, 0],
      [0.2, 0.03, 250],
      [0.45, 0, 0],
      [0.95, 0.02, 80],
      [1, 0, 0],
    ];
    for (const background of bgs)
      for (const l of range(0, 1, 6))
        for (const h of range(0, 315, 8))
          for (const c of [0, 0.1, 0.4])
            for (const contrast of [0, 30, 100])
              bad.push(...failures({ background, accent: [l, c, h], contrast }));
    expect(bad.slice(0, 10)).toEqual([]);
  });

  it("holds them for every preset", () => {
    for (const p of Object.values(PRESETS)) expect(failures(p)).toEqual([]);
  });

  it("more contrast moves text and borders away from the background", () => {
    const low = derive({ ...DEFAULT_LIGHT, contrast: 0 }).tokens;
    const high = derive({ ...DEFAULT_LIGHT, contrast: 100 }).tokens;
    expect(high["gray-400"][0]).toBeLessThan(low["gray-400"][0]);
    expect(high["gray-900"][0]).toBeLessThan(low["gray-900"][0]);
  });

  it("keeps the text ramp ordered and distinct at full contrast", () => {
    // (a dark background near 0.3 clips gray-800/1000 to white at every contrast: the ramp's own reach)
    for (const background of [
      [0.9, 0, 0],
      [1, 0, 0],
      [0.178, 0, 0],
      [0.12, 0, 0],
    ] as Lch[]) {
      const g = derive({ background, accent: DEFAULT_LIGHT.accent, contrast: 100 }).tokens;
      const ls = ["gray-700", "gray-900", "gray-800", "gray-1000"].map((n) => g[n][0]);
      const steps = ls.slice(1).map((l, i) => Math.abs(l - ls[i]));
      expect(Math.min(...steps), JSON.stringify(background)).toBeGreaterThan(0.01);
    }
  });

  it("decides light or dark from the background", () => {
    expect(derive(DEFAULT_LIGHT).dark).toBe(false);
    expect(derive(DEFAULT_DARK).dark).toBe(true);
  });

  it("round-trips hex", () => {
    for (const hex of ["#000000", "#ffffff", "#5b5bd6", "#e5484d", "#30a46c"]) {
      const lch = fromHex(hex);
      expect(lch).not.toBeNull();
      expect(toHex(lch as Lch)).toBe(hex);
    }
    expect(fromHex("#fff")).toEqual(fromHex("#ffffff"));
    expect(fromHex("blue")).toBeNull();
  });

  // the shared tokens.css (imported by styles.css and the docs site) carries the default triples' tokens for the
  // first paint; they must be exactly what derive() gives
  it("tokens.css holds the derived defaults", () => {
    const styles = readFileSync(join(process.cwd(), "../../packages/ui/styles/tokens.css"), "utf8");
    for (const [name, t] of [
      ["light", DEFAULT_LIGHT],
      ["dark", DEFAULT_DARK],
    ] as const) {
      const block = new RegExp(
        String.raw`/\* derived:${name} \*/([\s\S]*?)/\* end derived \*/`,
      ).exec(styles);
      expect(block, `derived:${name} block`).not.toBeNull();
      const got = Object.fromEntries(
        [...(block as RegExpExecArray)[1].matchAll(/(--[\w-]+):\s*([^;]+);/g)].map((m) => [
          m[1],
          m[2].trim(),
        ]),
      );
      expect(got).toEqual(derive(t).vars);
    }
  });
});
