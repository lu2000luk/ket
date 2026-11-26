// Theme mode, the light and dark theme triples, and density (08 §2.11, DESIGN.md "Color" → "Derivation"), stored in
// `ket:theme`, `ket:theme:light`, `ket:theme:dark` and `ket:density`. public/assets/theme.js applies the same before
// first paint from `ket:theme:<slot>:css`, the derived variables cached here.
// shortcut: stored per browser, not per member (the pre-paint script runs before the session is known); move to a
// member preference Op when one exists.
import {
  cssText,
  DEFAULT_DARK,
  DEFAULT_LIGHT,
  derive,
  isDark,
  normalizeBackground,
  PRESETS,
  type Preset,
  sameTriple,
  type Triple,
} from "./theme-derive";

export type Theme = "light" | "dark" | "system";
export type Density = "comfortable" | "compact";
/** Which of the two themes: light is used in light mode, dark in dark mode (system picks by the OS). */
export type Slot = "light" | "dark";
export const DEFAULTS: Record<Slot, Triple> = { light: DEFAULT_LIGHT, dark: DEFAULT_DARK };
/** every variable a theme writes, to clear them when the theme returns to its default */
const VARS = Object.keys(derive(DEFAULT_LIGHT).vars);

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

const systemDark = () =>
  typeof matchMedia === "function" && matchMedia("(prefers-color-scheme: dark)").matches;

export function getTheme(): Theme {
  const t = read("ket:theme");
  return t === "light" || t === "dark" ? t : "system";
}

export const activeSlot = (theme = getTheme()): Slot =>
  theme === "dark" || (theme === "system" && systemDark()) ? "dark" : "light";

const lch = (v: unknown) =>
  Array.isArray(v) && v.length === 3 && v.every((n) => typeof n === "number" && Number.isFinite(n));

/** The slot's triple; the default when nothing (or garbage) is stored. */
export function getTriple(slot: Slot): Triple {
  try {
    const t = JSON.parse(read(`ket:theme:${slot}`) ?? "null");
    if (t && lch(t.background) && lch(t.accent) && Number.isFinite(t.contrast)) return t;
  } catch {
    // not JSON: the default
  }
  return DEFAULTS[slot];
}

/** Keeps a triple inside its slot: the light theme has a light background, the dark theme a dark one. */
export function forSlot(slot: Slot, t: Triple): Triple {
  return {
    background: normalizeBackground(t.background, slot === "dark"),
    accent: t.accent,
    contrast: Math.round(Math.min(100, Math.max(0, t.contrast))),
  };
}

export function getDensity(): Density {
  return read("ket:density") === "compact" ? "compact" : "comfortable";
}

export function apply(theme = getTheme(), density = getDensity()) {
  const el = document.documentElement;
  const slot = activeSlot(theme);
  el.classList.toggle("dark", slot === "dark");
  el.classList.toggle("density-compact", density === "compact");
  for (const v of VARS) el.style.removeProperty(v);
  const t = getTriple(slot);
  if (!sameTriple(t, DEFAULTS[slot])) {
    for (const [k, v] of Object.entries(derive(t).vars)) el.style.setProperty(k, v);
  }
}

export function setTheme(theme: Theme) {
  write("ket:theme", theme);
  apply(theme);
}

/** Stores a slot's triple (`null` = back to the default) with its derived variables for the pre-paint script. */
export function setTriple(slot: Slot, triple: Triple | null) {
  const t = triple && forSlot(slot, triple);
  const custom = t && !sameTriple(t, DEFAULTS[slot]);
  write(`ket:theme:${slot}`, custom ? JSON.stringify(t) : null);
  write(`ket:theme:${slot}:css`, custom ? cssText(t) : null);
  apply();
}

/** A preset goes into the slot of its kind; the mode follows unless system mode already shows that slot, so the
 * choice always shows. */
export function applyPreset(name: Preset) {
  const t = PRESETS[name];
  const slot: Slot = isDark(t) ? "dark" : "light";
  setTriple(slot, t);
  if (getTheme() !== "system" || activeSlot() !== slot) setTheme(slot);
}

/** The preset a slot currently matches, if any. */
export function presetOf(slot: Slot): Preset | undefined {
  const t = getTriple(slot);
  return (Object.keys(PRESETS) as Preset[]).find((p) => sameTriple(PRESETS[p], t));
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
