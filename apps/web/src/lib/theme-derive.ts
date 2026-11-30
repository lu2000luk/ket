// Theme derivation (DESIGN.md "Color" → "Derivation"): every color token comes from three inputs, a background, an
// accent and a contrast, in OKLCH. Self-contained (no imports) so the sweep test and the styles.css sync test can use
// it directly. TS rather than CSS relative colors: the contrast guarantees need a search on L, which CSS cannot do.

/** [L 0–1, C 0–0.4, H 0–360] */
export type Lch = [number, number, number];
export type Triple = { background: Lch; accent: Lch; contrast: number };

// ---- color math (Björn Ottosson's OKLab, WCAG 2 luminance) ----

function linearRgb([l, c, h]: Lch): [number, number, number] {
  const a = c * Math.cos((h * Math.PI) / 180);
  const b = c * Math.sin((h * Math.PI) / 180);
  const l_ = (l + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const m_ = (l - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const s_ = (l - 0.0894841775 * a - 1.291485548 * b) ** 3;
  return [
    4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_,
    -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_,
    -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_,
  ];
}

const inGamut = (x: Lch) => linearRgb(x).every((v) => v >= -1e-4 && v <= 1 + 1e-4);

/** The largest sRGB chroma at this lightness and hue. */
export function maxChroma(l: number, h: number): number {
  let lo = 0;
  let hi = 0.4;
  for (let i = 0; i < 18; i++) {
    const mid = (lo + hi) / 2;
    if (inGamut([l, mid, h])) lo = mid;
    else hi = mid;
  }
  return lo;
}

/** Into sRGB by lowering chroma only (CSS Color 4 gamut mapping keeps L and H). */
export function clampGamut([l, c, h]: Lch): Lch {
  const L = Math.min(1, Math.max(0, l));
  return [L, Math.min(Math.max(0, c), maxChroma(L, h)), ((h % 360) + 360) % 360];
}

/** WCAG relative luminance */
export function luminance(x: Lch): number {
  const [r, g, b] = linearRgb(x).map((v) => Math.min(1, Math.max(0, v)));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function contrast(a: Lch, b: Lch): number {
  const [x, y] = [luminance(a), luminance(b)].sort((p, q) => q - p);
  return (x + 0.05) / (y + 0.05);
}

const toSrgb = (v: number) => {
  const c = Math.min(1, Math.max(0, v));
  return c <= 0.0031308 ? 12.92 * c : 1.055 * c ** (1 / 2.4) - 0.055;
};
const toLinear = (v: number) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);

export function toHex(x: Lch): string {
  return `#${linearRgb(clampGamut(x))
    .map((v) =>
      Math.round(toSrgb(v) * 255)
        .toString(16)
        .padStart(2, "0"),
    )
    .join("")}`;
}

/** `#rrggbb` (or `#rgb`) to OKLCH; null when it is not a hex color. */
export function fromHex(hex: string): Lch | null {
  const m = /^#?([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(hex.trim());
  if (!m) return null;
  const s = m[1].length === 3 ? [...m[1]].map((d) => d + d).join("") : m[1];
  return fromLinear([0, 2, 4].map((i) => toLinear(Number.parseInt(s.slice(i, i + 2), 16) / 255)));
}

function fromLinear([r, g, b]: number[]): Lch {
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const mm = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const ss = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  const L = 0.2104542553 * l + 0.793617785 * mm - 0.0040720468 * ss;
  const A = 1.9779984951 * l - 2.428592205 * mm + 0.4505937099 * ss;
  const B = 0.0259040371 * l + 0.7827717662 * mm - 0.808675766 * ss;
  const C = Math.hypot(A, B);
  const H = C < 1e-4 ? 0 : ((((Math.atan2(B, A) * 180) / Math.PI) % 360) + 360) % 360;
  return [L, C < 1e-4 ? 0 : C, H];
}

const round = (v: number, d: number) => {
  const r = Number(v.toFixed(d));
  return Object.is(r, -0) ? 0 : r;
};
/** `fg` at `alpha` over `bg`, composited in sRGB like the browser paints `color-mix(in srgb, fg a%, transparent)` */
export function over(fg: Lch, alpha: number, bg: Lch): Lch {
  const [f, b] = [fg, bg].map((x) => linearRgb(clampGamut(x)).map(toSrgb));
  return fromLinear(f.map((v, i) => toLinear(alpha * v + (1 - alpha) * b[i])));
}

/** `oklch(L C H)`, 3 decimals for L and C (oklch-skill formatting) */
export const css = ([l, c, h]: Lch) =>
  `oklch(${round(l, 3)} ${round(c, 3)} ${c < 0.0005 ? 0 : round(h, 3)})`;

// ---- the derivation ----

/** Lightness ranges for the background: light themes stay light, dark themes dark (no muddy middle). */
export const LIGHT_RANGE: [number, number] = [0.9, 1];
export const DARK_RANGE: [number, number] = [0.12, 0.3];
/** The surface tint is kept subtle: at most this much chroma on the background. */
export const MAX_BG_CHROMA = 0.04;
export const DEFAULT_CONTRAST = 30;

/** Text ≥ 4.5:1, UI (control borders, solids, rings, chart marks) ≥ 3:1, against every surface. */
export const MIN_TEXT = 4.5;
export const MIN_UI = 3;
/** The accent fill against the background it sits on */
export const MIN_FILL = 1.5;

/** Lightness offsets from the background at the default contrast (from Ket's hand-tuned ramps), and each step's
 * chroma as a multiple of the background's. Light: the default content ramp; dark: stone. */
const STEPS = {
  light: {
    frame: [-0.029, 3],
    popover: [0.009, 0],
    "gray-200": [-0.018, 1],
    "gray-300": [-0.035, 3],
    "gray-400": [-0.065, 4],
    "gray-500": [-0.113, 7],
    "gray-600": [-0.371, 13],
    "gray-700": [-0.549, 15],
    "gray-800": [-0.717, 5],
    "gray-900": [-0.492, 14],
    "gray-1000": [-0.781, 6],
  },
  dark: {
    frame: [-0.031, 0.85],
    popover: [0.038, 1.28],
    "gray-200": [0.038, 1.28],
    "gray-300": [0.064, 1.4],
    "gray-400": [0.09, 1.5],
    "gray-500": [0.143, 1.82],
    "gray-600": [0.342, 2.7],
    "gray-700": [0.375, 2.77],
    "gray-800": [0.691, 1.06],
    "gray-900": [0.531, 2.13],
    "gray-1000": [0.807, 0.21],
  },
} as const satisfies Record<string, Record<string, [number, number]>>;

/** The chroma multiples act fully up to this background chroma, then add the same absolute amount: a strongly
 * tinted background does not turn its borders and text into colors. */
const TINT = { light: 0.002, dark: 0.006 };

// status hues and chart series: fixed hues (one color, one meaning), lightness and chroma per kind, then held to the
// contrast minimums. [fill, text] per kind.
const STATUS = {
  light: {
    success: [
      [0.627, 0.17, 149.214],
      [0.527, 0.137, 150.069],
    ],
    warning: [
      [0.666, 0.157, 58.318],
      [0.554, 0.121, 66.442],
    ],
    destructive: [
      [0.577, 0.215, 27.325],
      [0.538, 0.189, 26.399],
    ],
    info: [
      [0.594, 0.179, 257.9],
      [0.517, 0.173, 258.766],
    ],
  },
  dark: {
    success: [
      [0.723, 0.192, 149.579],
      [0.8, 0.182, 151.711],
    ],
    warning: [
      [0.769, 0.165, 70.08],
      [0.837, 0.164, 84.429],
    ],
    destructive: [
      [0.637, 0.208, 25.331],
      [0.711, 0.166, 22.216],
    ],
    info: [
      [0.623, 0.188, 259.815],
      [0.714, 0.143, 254.624],
    ],
  },
} as const satisfies Record<string, Record<string, [Lch, Lch]>>;

const CHARTS: Lch[] = [
  [0.6, 0.104, 184.704],
  [0.666, 0.157, 58.318],
  [0.592, 0.218, 0.584],
  [0.627, 0.17, 149.214],
  [0.609, 0.111, 221.723],
  [0.646, 0.194, 41.116],
  [0.558, 0.252, 302.321],
  [0.648, 0.175, 131.684],
  [0.554, 0.041, 257.417],
];
/** JSON and code syntax text (JsonInspector): keys, strings, numbers, booleans; fixed hues, held >= 4.5:1 like text */
const SYNTAX = {
  light: {
    key: [0.48, 0.2, 310],
    string: [0.52, 0.19, 32],
    number: [0.48, 0.2, 268],
    boolean: [0.5, 0.11, 200],
  },
  dark: {
    key: [0.78, 0.13, 310],
    string: [0.78, 0.13, 50],
    number: [0.76, 0.13, 280],
    boolean: [0.8, 0.1, 195],
  },
} as const satisfies Record<string, Record<string, Lch>>;

/** chart series 1 when the accent has no hue to show (a gray accent) */
const CHART_1_FALLBACK: Lch = [0.585, 0.204, 277.117];

/** Contrast 0–100 → a multiplier on every lightness offset: 30 is 1, 0 is 0.6, 100 is 2. */
export const spread = (c: number) => {
  const x = Math.min(100, Math.max(0, c));
  return x < DEFAULT_CONTRAST
    ? 0.6 + (0.4 * x) / DEFAULT_CONTRAST
    : 1 + (x - DEFAULT_CONTRAST) / 70;
};

/** A step's lightness offset at contrast multiplier `k` (0.6–2). Up to 1 it scales; above, the extra shrinks as the
 * step nears the end of the L range (b + (k−1)·b·(G−b)/G, monotone for k ≤ 2), so high contrast keeps the steps
 * ordered and distinct instead of clipping several to black or white. */
export function offset(l: number, d: number, k: number): number {
  const b = Math.abs(d) * Math.min(k, 1);
  const room = d < 0 ? l : 1 - l;
  if (k <= 1 || b >= room) return Math.sign(d) * b;
  return Math.sign(d) * (b + ((k - 1) * b * (room - b)) / room);
}

/** Moves L in `dir` (−1 darker, +1 lighter) until `x` has `min` contrast against every color in `bgs`; chroma is
 * re-clamped to the gamut at each lightness. */
function hold(x: Lch, bgs: Lch[], min: number, dir: number): Lch {
  const ys = bgs.map(luminance);
  const low = (c: Lch) => {
    const y = luminance(c);
    return ys.some((b) => (Math.max(y, b) + 0.05) / (Math.min(y, b) + 0.05) < min);
  };
  let cur = clampGamut(x);
  for (let i = 0; i < 200 && low(cur); i++) {
    if ((dir < 0 && cur[0] <= 0) || (dir > 0 && cur[0] >= 1)) break;
    cur = clampGamut([cur[0] + dir * 0.005, x[1], x[2]]);
  }
  return cur;
}

/** The surfaces text and UI are held against */
export const SURFACES = ["frame", "gray-100", "gray-200", "gray-300", "gray-400", "popover"];
/** Tinted fills text sits on (styles.css `--brand-subtle`; status chips use `bg-<status>/16` at most) */
export const BRAND_SUBTLE = { light: 0.1, dark: 0.16 };
export const STATUS_TINT = 0.16;

export const isDark = (t: Triple) => t.background[0] < 0.5;

/** The background as the derivation uses it: L inside its kind's range, chroma at most MAX_BG_CHROMA. */
export function normalizeBackground([l, c, h]: Lch, dark = l < 0.5): Lch {
  const [lo, hi] = dark ? DARK_RANGE : LIGHT_RANGE;
  return clampGamut([Math.min(hi, Math.max(lo, l)), Math.min(c, MAX_BG_CHROMA), h]);
}

export type Derived = { dark: boolean; tokens: Record<string, Lch>; vars: Record<string, string> };

export function derive(t: Triple): Derived {
  const dark = isDark(t);
  const kind = dark ? "dark" : "light";
  const bg = normalizeBackground(t.background);
  const k = spread(t.contrast);
  const away = dark ? 1 : -1; // the direction text and borders move from the background
  const tokens: Record<string, Lch> = { "gray-100": bg };
  for (const [name, [d, cr]] of Object.entries(STEPS[kind])) {
    tokens[name] = clampGamut([
      bg[0] + offset(bg[0], d, k),
      bg[1] + (cr - 1) * Math.min(bg[1], TINT[kind]),
      bg[2],
    ]);
  }
  // gray-400 is the active sidebar row and the dark segmented control: text sits on it too
  const surfaces = SURFACES.map((n) => tokens[n]);
  for (const n of ["gray-600", "gray-700", "gray-800"])
    tokens[n] = hold(tokens[n], surfaces, MIN_UI, away);
  for (const n of ["gray-900", "gray-1000"]) tokens[n] = hold(tokens[n], surfaces, MIN_TEXT, away);

  // accent: the fill is the accent itself; its label is white or the theme's ink, whichever needs the smaller move
  // a fill that melts into the background (black on dark, near-white on light) is moved until it separates
  const accent = hold(t.accent, [bg], MIN_FILL, away);
  const ink = dark ? tokens["gray-100"] : tokens["gray-1000"];
  const options = [
    { fg: [1, 0, 0] as Lch, fill: hold(accent, [[1, 0, 0]], MIN_TEXT, -1) },
    { fg: ink, fill: hold(accent, [ink], MIN_TEXT, 1) },
  ].filter((o) => contrast(o.fg, o.fill) >= MIN_TEXT);
  const pick = options.sort(
    (a, b) => Math.abs(a.fill[0] - accent[0]) - Math.abs(b.fill[0] - accent[0]),
  )[0] ?? {
    fg: [1, 0, 0] as Lch,
    fill: hold(accent, [[1, 0, 0]], MIN_TEXT, -1),
  };
  tokens.brand = pick.fill;
  tokens["brand-foreground"] = pick.fg;
  const [al, ac, ah] = accent;
  tokens["brand-ring"] = hold(
    [al + (dark ? 0.134 : 0) * k, ac * (dark ? 0.85 : 1), ah],
    surfaces,
    MIN_UI,
    away,
  );
  const subtle = tokens[dark ? "brand-ring" : "brand"];
  tokens["brand-text"] = hold(
    [al + (dark ? 0.207 : -0.043) * k, ac * (dark ? 0.72 : 0.97), ah],
    [...surfaces, ...surfaces.map((s) => over(subtle, BRAND_SUBTLE[kind], s))],
    MIN_TEXT,
    away,
  );

  for (const [name, [fill, text]] of Object.entries(STATUS[kind])) {
    const f = hold(fill, surfaces, MIN_UI, away);
    tokens[name] = f;
    tokens[`${name}-foreground`] = hold(
      [f[0] + (text[0] - fill[0]) * k, text[1], text[2]],
      [...surfaces, ...surfaces.map((s) => over(f, STATUS_TINT, s))],
      MIN_TEXT,
      away,
    );
  }
  const series = [ac >= 0.03 ? accent : CHART_1_FALLBACK, ...CHARTS];
  series.forEach((s, i) => {
    tokens[`chart-${i + 1}`] = hold(s, surfaces, MIN_UI, away);
  });

  for (const [name, x] of Object.entries(SYNTAX[kind]))
    tokens[`syntax-${name}`] = hold(x, surfaces, MIN_TEXT, away);

  const vars: Record<string, string> = {};
  for (const [n, v] of Object.entries(tokens)) vars[`--${n}`] = css(v);
  return { dark, tokens, vars };
}

/** The derived variables as one `style` text (the pre-paint cache in localStorage) */
export const cssText = (t: Triple) =>
  Object.entries(derive(t).vars)
    .map(([k, v]) => `${k}:${v}`)
    .join(";");

// ---- defaults and presets ----

/** Ket light: the cool near-white content ramp, indigo */
export const DEFAULT_LIGHT: Triple = {
  background: [0.991, 0.001, 286.376],
  accent: [0.54, 0.184, 278.285],
  contrast: DEFAULT_CONTRAST,
};
/** Ket dark: stone, indigo */
export const DEFAULT_DARK: Triple = {
  background: [0.178, 0.005, 52.3],
  accent: [0.552, 0.178, 279.59],
  contrast: DEFAULT_CONTRAST,
};

export const PRESETS = {
  light: DEFAULT_LIGHT,
  dark: DEFAULT_DARK,
  paper: { background: [0.985, 0.006, 85], accent: [0.553, 0.195, 38.402], contrast: 30 },
  mint: { background: [0.985, 0.008, 165], accent: [0.508, 0.118, 165.612], contrast: 30 },
  "light-contrast": { background: [1, 0, 0], accent: [0.488, 0.243, 264.376], contrast: 80 },
  midnight: { background: [0.2, 0.03, 264], accent: [0.546, 0.245, 262.881], contrast: 30 },
  graphite: { background: [0.17, 0, 0], accent: [0.97, 0, 0], contrast: 30 },
  plum: { background: [0.19, 0.025, 320], accent: [0.586, 0.253, 17.585], contrast: 30 },
  "dark-contrast": { background: [0.12, 0, 0], accent: [0.6, 0.22, 280], contrast: 80 },
} satisfies Record<string, Triple>;
export type Preset = keyof typeof PRESETS;

export const sameTriple = (a: Triple, b: Triple) =>
  a.contrast === b.contrast &&
  [0, 1, 2].every(
    (i) =>
      Math.abs(a.background[i] - b.background[i]) < 1e-6 &&
      Math.abs(a.accent[i] - b.accent[i]) < 1e-6,
  );
