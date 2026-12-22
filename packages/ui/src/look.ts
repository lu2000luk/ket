// The look of Ket's embedded widgets (feedback widget, crash report dialog, consent banner): stored per env in the
// dashboard's widget studio (Op `feedback_settings.update`, key `look`), served with the widget config and the
// bootstrap, merged under the options passed in code (code wins). Colors come from three inputs, as in the
// dashboard: an accent, a background and a contrast; the rest is derived in OKLCH, with WCAG 2 minimums held by
// moving lightness away from the background (text 4.5:1, controls 3:1).

export interface TriggerLook {
  position?: "bottom-right" | "bottom-left" | "top-right" | "top-left";
  /** Pixels from the side edge (default 16). */
  x?: number;
  /** Pixels from the top or bottom edge (default 16). */
  y?: number;
  /** "" shows the icon only. */
  label?: string;
  /** An emoji or a built-in icon name (`thumbs-up`, `smile`, `heart`, `star`, …). */
  icon?: string;
  size?: "sm" | "md" | "lg";
}

export interface Look {
  /** Default "light" (the banner: "auto"); "auto" follows `prefers-color-scheme`. */
  scheme?: "light" | "dark" | "auto";
  /** `#rrggbb`. */
  accent?: string;
  /** `#rrggbb`: the light surface; the dark one is derived from its hue (or the other way round). */
  background?: string;
  /** 0..100, default 30. */
  contrast?: number;
  /** Corner radius in pixels. */
  radius?: number;
  /** A CSS font-family list. */
  font?: string;
  /** The z-index of the floating layers. */
  z?: number;
  /** The "Powered by Ket" line (default true). */
  branding?: boolean;
  /** CSS custom properties set on the host, e.g. `{"--ket-fb-backdrop": "rgb(0 0 0/.6)"}`. */
  vars?: Record<string, string>;
  trigger?: TriggerLook;
  /** Widget texts by locale (`en`, `de-AT`, …), as the `strings` option takes them. */
  strings?: Record<string, Record<string, unknown>>;
}

/** `b` over `a`, nested objects merged one level deep (code options over the env's look). */
export const mergeLook = (a?: Look | null, b?: Look | null): Look => ({
  ...a,
  ...defined(b),
  trigger: { ...a?.trigger, ...defined(b?.trigger) },
  vars: { ...a?.vars, ...b?.vars },
  strings: { ...a?.strings, ...b?.strings },
});

/** `o` without its undefined keys: an unset code option must not erase the env's value. */
export const defined = <T extends object>(o?: T | null): Partial<T> =>
  Object.fromEntries(Object.entries(o ?? {}).filter(([, v]) => v !== undefined)) as Partial<T>;

/** The texts of `locale` in a look: the exact tag, then its language. */
export const lookStrings = (l: Look, locale: string): Record<string, unknown> => {
  const s = l.strings ?? {};
  // an empty text is a cleared one: the built-in text stays
  const set = (o?: Record<string, unknown>) =>
    Object.fromEntries(Object.entries(o ?? {}).filter(([, v]) => v !== ""));
  return { ...set(s[locale.split(/[-_]/)[0].toLowerCase()]), ...set(s[locale]) };
};

type Lch = [number, number, number];

const cube = (l: number, a: number, b: number) => [
  (l + 0.3963377774 * a + 0.2158037573 * b) ** 3,
  (l - 0.1055613458 * a - 0.0638541728 * b) ** 3,
  (l - 0.0894841775 * a - 1.291485548 * b) ** 3,
];
function linear([l, c, h]: Lch): number[] {
  const r = (h * Math.PI) / 180;
  const [x, y, z] = cube(l, c * Math.cos(r), c * Math.sin(r));
  return [
    4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
    -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
    -0.0041960863 * x - 0.7034186147 * y + 1.707614701 * z,
  ];
}
const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));

/** Into sRGB by lowering chroma only (CSS Color 4 keeps L and H). */
function gamut([l, c, h]: Lch): Lch {
  const L = clamp(l, 0, 1);
  let C = c;
  while (C > 0.001 && linear([L, C, h]).some((v) => v < -1e-4 || v > 1 + 1e-4)) C *= 0.94;
  return [L, C, h];
}

const lum = (x: Lch) => {
  const [r, g, b] = linear(gamut(x)).map((v) => clamp(v, 0, 1));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
/** WCAG 2 contrast ratio. */
export const ratio = (a: Lch, b: Lch) => {
  const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p);
  return (x + 0.05) / (y + 0.05);
};

/** `#rrggbb` to OKLCH; null when it is not one. */
export function fromHex(hex: string | undefined): Lch | null {
  const m = /^#([0-9a-f]{6})$/i.exec(hex?.trim() ?? "");
  if (!m) return null;
  const [r, g, b] = [0, 2, 4].map((i) => {
    const v = Number.parseInt(m[1].slice(i, i + 2), 16) / 255;
    return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  });
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const mm = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  const A = 1.9779984951 * l - 2.428592205 * mm + 0.4505937099 * s;
  const B = 0.0259040371 * l + 0.7827717662 * mm - 0.808675766 * s;
  const C = Math.hypot(A, B);
  return [
    0.2104542553 * l + 0.793617785 * mm - 0.0040720468 * s,
    C < 1e-4 ? 0 : C,
    C < 1e-4 ? 0 : ((Math.atan2(B, A) * 180) / Math.PI + 360) % 360,
  ];
}

export function toHex(x: Lch): string {
  return `#${linear(gamut(x))
    .map((v) => {
      const c = clamp(v, 0, 1);
      const s = c <= 0.0031308 ? 12.92 * c : 1.055 * c ** (1 / 2.4) - 0.055;
      return Math.round(s * 255)
        .toString(16)
        .padStart(2, "0");
    })
    .join("")}`;
}

/** Moves L away from `bg` (direction `dir`) until `min` contrast (plus a margin for the hex rounding) or the end. */
function away([l, c, h]: Lch, bg: Lch, min: number, dir: number): Lch {
  let L = l;
  while (ratio([L, c, h], bg) < min + 0.1 && L > 0 && L < 1) L = clamp(L + dir * 0.01, 0, 1);
  return [L, c, h];
}

export interface Tokens {
  bg: string;
  fg: string;
  muted: string;
  /** Control borders, ≥ 3:1. */
  border: string;
  /** Hairlines (cards, dividers), no minimum. */
  line: string;
  accent: string;
  "accent-fg": string;
  /** The accent as text on the background, ≥ 4.5:1. */
  link: string;
  error: string;
}

/** The colors of one scheme from the three inputs (each optional; `accent0` is the widget's default accent). */
export function derive(look: Look, dark: boolean, accent0 = "#1d4ed8"): Tokens {
  const [L, C, H] = fromHex(look.background) ?? [1, 0, 0];
  // a light input is the light surface and mirrors into the dark one, and the other way round
  const m = L < 0.5 ? L : 1.17 - L;
  const bl = dark ? clamp(m, 0.12, 0.3) : clamp(1.17 - m, 0.9, 1);
  const bg: Lch = [bl, Math.min(C, 0.04), H];
  const k = clamp(look.contrast ?? 30, 0, 100);
  const spread = k <= 30 ? 0.6 + (0.4 * k) / 30 : 1 + (k - 30) / 70;
  const dir = dark ? 1 : -1;
  const tone = (d: number, min: number) =>
    away([bl + dir * d * spread, Math.min(C, 0.02), H], bg, min, dir);
  let acc = away(fromHex(look.accent) ?? fromHex(accent0) ?? [0.5, 0.2, 264], bg, 3, dir);
  const white: Lch = [1, 0, 0];
  const ink: Lch = [0.15, 0, 0];
  const on = ratio(acc, white) >= ratio(acc, ink) ? white : ink;
  acc = away(acc, on, 4.5, on === white ? -1 : 1);
  return {
    bg: toHex(bg),
    fg: toHex(tone(0.78, 7)),
    muted: toHex(tone(0.42, 4.5)),
    border: toHex(tone(0.3, 3)),
    line: toHex(tone(0.09, 1)),
    accent: toHex(acc),
    "accent-fg": toHex(on),
    link: toHex(away(acc, bg, 4.5, dir)),
    error: toHex(away([dark ? 0.78 : 0.5, 0.19, 25], bg, 4.5, dir)),
  };
}

// values reach a <style> text: nothing that could close the rule, open a comment or load a URL
const safe = (v: unknown) => String(v).replace(/[;{}<>\\@]|\/\*|\*\/|url\(/gi, "");

/**
 * The `<style>` text of a look for one widget: the derived colors for `scheme` (both schemes for "auto") and the
 * radius, font, z-index, trigger offsets and custom variables, on `sel` (the widget's `:host` selector) with the
 * variable prefix `p` (`ket-fb`, `ket-banner`). `map` renames tokens (the banner's border is a hairline).
 */
export function lookCss(
  look: Look,
  o: {
    sel: string;
    p: string;
    scheme: string;
    accent?: string;
    colors?: boolean;
    map?: Record<string, string>;
  },
): string {
  const vars = (t: Tokens) =>
    Object.keys(t)
      .map((k) => `--${o.p}-${k}:${t[(o.map?.[k] ?? k) as keyof Tokens]}`)
      .join(";");
  const colors =
    o.colors || look.accent || look.background || look.contrast !== undefined
      ? o.scheme === "auto"
        ? `${o.sel}{${vars(derive(look, false, o.accent))}}@media (prefers-color-scheme:dark){${o.sel}{${vars(derive(look, true, o.accent))}}}`
        : `${o.sel}{${vars(derive(look, o.scheme === "dark", o.accent))}}`
      : "";
  const t = look.trigger ?? {};
  const rest = [
    look.radius !== undefined && `--${o.p}-radius:${Number(look.radius)}px`,
    look.font && `--${o.p}-font:${safe(look.font)}`,
    look.z !== undefined && `--${o.p}-z:${Math.trunc(Number(look.z))}`,
    t.x !== undefined && `--${o.p}-x:${Number(t.x)}px`,
    t.y !== undefined && `--${o.p}-y:${Number(t.y)}px`,
    ...Object.entries(look.vars ?? {})
      .filter(([k]) => /^--[\w-]+$/.test(k))
      .map(([k, v]) => `${k}:${safe(v)}`),
  ].filter(Boolean);
  return colors + (rest.length ? `${o.sel}{${rest.join(";")}}` : "");
}
