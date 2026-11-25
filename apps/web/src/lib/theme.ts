// Theme (mode, base palette, accent) and density (08 §2.11, DESIGN.md "Theming"), stored in `ket:theme`,
// `ket:theme:base`, `ket:theme:accent` and `ket:density`. public/assets/theme.js applies the same before first paint.
// shortcut: stored per browser, not per member (the pre-paint script runs before the session is known); move to a
// member preference Op when one exists.
export type Theme = "light" | "dark" | "system";
export type Density = "comfortable" | "compact";
/** `default` = Ket's own light ramp and stone in dark; the rest are shadcn/ui v4 bases in both modes */
export const BASES = ["default", "neutral", "stone", "zinc", "slate", "gray"] as const;
export type Base = (typeof BASES)[number];
export const ACCENTS = ["indigo", "blue", "violet", "green", "orange", "rose", "mono"] as const;
export type Accent = (typeof ACCENTS)[number];

/** The light fill of each accent (styles.css `[data-accent]`), for the swatches */
export const SWATCH: Record<Accent, string> = {
  indigo: "#5b5bd6",
  blue: "oklch(54.6% 0.245 262.881)",
  violet: "oklch(54.1% 0.281 293.009)",
  green: "oklch(50.8% 0.118 165.612)",
  orange: "oklch(55.3% 0.195 38.402)",
  rose: "oklch(58.6% 0.253 17.585)",
  mono: "var(--gray-1000)",
};

function read(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

function write(key: string, value: string | null) {
  try {
    if (value === null) localStorage.removeItem(key);
    else localStorage.setItem(key, value);
  } catch {
    // storage blocked (private mode): the choice lasts for this page only
  }
}

const dark = () =>
  typeof matchMedia === "function" && matchMedia("(prefers-color-scheme: dark)").matches;

const oneOf = <T extends string>(list: readonly T[], v: string | null, fallback: T): T =>
  list.includes(v as T) ? (v as T) : fallback;

export function getTheme(): Theme {
  const t = read("ket:theme");
  return t === "light" || t === "dark" ? t : "system";
}

export const getBase = (): Base => oneOf(BASES, read("ket:theme:base"), "default");
export const getAccent = (): Accent => oneOf(ACCENTS, read("ket:theme:accent"), "indigo");

export function getDensity(): Density {
  return read("ket:density") === "compact" ? "compact" : "comfortable";
}

export function apply(theme = getTheme(), density = getDensity()) {
  const el = document.documentElement;
  el.classList.toggle("dark", theme === "dark" || (theme === "system" && dark()));
  el.classList.toggle("density-compact", density === "compact");
  const base = getBase();
  const accent = getAccent();
  if (base === "default") delete el.dataset.base;
  else el.dataset.base = base;
  if (accent === "indigo") delete el.dataset.accent;
  else el.dataset.accent = accent;
}

export function setTheme(theme: Theme) {
  write("ket:theme", theme);
  apply(theme);
}

export function setBase(base: Base) {
  write("ket:theme:base", base === "default" ? null : base);
  apply();
}

export function setAccent(accent: Accent) {
  write("ket:theme:accent", accent === "indigo" ? null : accent);
  apply();
}

export function setDensity(density: Density) {
  write("ket:density", density);
  apply(undefined, density);
}

/** Follows the OS while the theme is `system`; returns the unsubscribe. */
export function watchSystemTheme(): () => void {
  if (typeof matchMedia !== "function") return () => {};
  const mq = matchMedia("(prefers-color-scheme: dark)");
  const h = () => getTheme() === "system" && apply();
  mq.addEventListener("change", h);
  return () => mq.removeEventListener("change", h);
}
