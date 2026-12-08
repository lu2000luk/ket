// Motion for UI Kit items (19 §13.4): the kit runtime's presets, the curve editor's cubic-bezier and spring math,
// and the `ui.json` motion spec it writes (`{preset, duration, easing | spring, stagger}`), mirrored from
// `@ket/ui-kit/runtime` so the preview and the shipped UI move the same.

export const PRESETS = {
  none: null,
  fade: { ms: 160, easing: "ease-out" },
  "fade-fast": { ms: 110, easing: "ease-out" },
  slide: { ms: 200, easing: "cubic-bezier(.2,.8,.2,1)" },
  scale: { ms: 180, easing: "cubic-bezier(.2,.8,.2,1)" },
  "spring-subtle": { ms: 320, easing: "cubic-bezier(.34,1.3,.64,1)" },
  "spring-bouncy": { ms: 420, easing: "cubic-bezier(.34,1.56,.64,1)" },
  sheet: { ms: 280, easing: "cubic-bezier(.32,.72,0,1)" },
} as const;
export type Preset = keyof typeof PRESETS;
export const PRESET_NAMES = Object.keys(PRESETS) as Preset[];

export interface Spring {
  stiffness: number;
  damping: number;
  mass: number;
}
export interface MotionSpec {
  preset?: Preset;
  duration?: number;
  easing?: string;
  spring?: Spring;
  stagger?: number;
}
export type Motion = Preset | MotionSpec;
export type Bezier = [number, number, number, number];

const NAMED: Record<string, Bezier> = {
  linear: [0, 0, 1, 1],
  ease: [0.25, 0.1, 0.25, 1],
  "ease-in": [0.42, 0, 1, 1],
  "ease-out": [0, 0, 0.58, 1],
  "ease-in-out": [0.42, 0, 0.58, 1],
};

/** The four control values of a CSS easing (`cubic-bezier(…)` or a keyword), or null. */
export function parseBezier(s: string | undefined): Bezier | null {
  if (!s) return null;
  const k = NAMED[s.trim()];
  if (k) return [...k];
  const m =
    /^cubic-bezier\(\s*(-?[\d.]+)\s*,\s*(-?[\d.]+)\s*,\s*(-?[\d.]+)\s*,\s*(-?[\d.]+)\s*\)$/.exec(
      s.trim(),
    );
  if (!m) return null;
  const v = m.slice(1).map(Number) as Bezier;
  return v.every(Number.isFinite) ? v : null;
}

const r2 = (n: number) => Math.round(n * 100) / 100;
/** `cubic-bezier(x1,y1,x2,y2)` with x clamped to 0..1 (CSS requires it) and two decimals. */
export function formatBezier([x1, y1, x2, y2]: Bezier): string {
  const x = (n: number) => r2(Math.min(1, Math.max(0, n)));
  return `cubic-bezier(${x(x1)},${r2(y1)},${x(x2)},${r2(y2)})`;
}

/** The point at parameter t of the curve from (0,0) to (1,1). */
export function bezierPoint(t: number, [x1, y1, x2, y2]: Bezier): [number, number] {
  const u = 1 - t;
  const b = (a: number, c: number) => 3 * u * u * t * a + 3 * u * t * t * c + t * t * t;
  return [b(x1, x2), b(y1, y2)];
}

/** A damped spring from 0 to 1, sampled every 1/120 s until it settles (≤ 3 s): [values, settle ms]. */
export function springSamples({ stiffness, damping, mass }: Spring): [number[], number] {
  let x = 0;
  let v = 0;
  const dt = 1 / 120;
  const pts = [0];
  let t = 0;
  for (; t < 3; t += dt) {
    v += ((-stiffness * (x - 1) - damping * v) / mass) * dt;
    x += v * dt;
    pts.push(x);
    if (Math.abs(x - 1) < 0.001 && Math.abs(v) < 0.01) break;
  }
  return [pts, Math.round(t * 1000)];
}

/** The CSS `linear()` easing and duration of a spring, as the kit runtime computes it. */
export function springEasing(s: Spring): [string, number] {
  const [pts, ms] = springSamples(s);
  const step = Math.max(1, Math.floor(pts.length / 48));
  const keep = pts.filter((_, i) => i % step === 0);
  keep.push(1);
  return [`linear(${keep.map((p) => Math.round(p * 1000) / 1000).join(",")})`, ms];
}

export const DEFAULT_SPRING: Spring = { stiffness: 170, damping: 26, mass: 1 };

/** A motion as {preset, ms, easing, stagger} for the editor (a preset name expands to its defaults). */
export function resolveMotion(m: Motion | undefined) {
  const spec: MotionSpec = typeof m === "string" ? { preset: m } : (m ?? {});
  const preset = spec.preset ?? "fade";
  const base = PRESETS[preset] ?? PRESETS.fade;
  const [easing, ms] = spec.spring
    ? springEasing(spec.spring)
    : [spec.easing ?? base?.easing ?? "ease-out", base?.ms ?? 160];
  return {
    preset,
    ms: spec.duration ?? ms,
    easing,
    stagger: spec.stagger ?? 0,
    spring: spec.spring,
  };
}

/** The shortest spec for `ui.json`: a bare preset name when nothing is tuned. */
export function compactMotion(m: MotionSpec): Motion {
  const keys = Object.entries(m).filter(([, v]) => v !== undefined && v !== 0);
  if (keys.length === 1 && keys[0][0] === "preset") return m.preset as Preset;
  return Object.fromEntries(keys) as MotionSpec;
}

/** Whether a spec is valid for the server's push check (the same limits). */
export function motionValid(m: MotionSpec): boolean {
  if (
    m.duration !== undefined &&
    !(Number.isInteger(m.duration) && m.duration >= 0 && m.duration <= 5000)
  )
    return false;
  if (
    m.stagger !== undefined &&
    !(Number.isInteger(m.stagger) && m.stagger >= 0 && m.stagger <= 1000)
  )
    return false;
  if (m.easing !== undefined && !parseBezier(m.easing)) return false;
  const s = m.spring;
  if (
    s &&
    !(
      s.stiffness >= 1 &&
      s.stiffness <= 2000 &&
      s.damping >= 0 &&
      s.damping <= 200 &&
      s.mass >= 0.1 &&
      s.mass <= 20
    )
  )
    return false;
  return true;
}
