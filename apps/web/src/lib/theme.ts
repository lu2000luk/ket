// Light / dark / system theme and density (08 §2.11), stored in `ket:theme` / `ket:density` (08 §2.8 allowed keys).
// public/assets/theme.js applies the same before first paint.
export type Theme = "light" | "dark" | "system";
export type Density = "comfortable" | "compact";

function read(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

function write(key: string, value: string) {
  try {
    localStorage.setItem(key, value);
  } catch {
    // storage blocked (private mode): the choice lasts for this page only
  }
}

const dark = () =>
  typeof matchMedia === "function" && matchMedia("(prefers-color-scheme: dark)").matches;

export function getTheme(): Theme {
  const t = read("ket:theme");
  return t === "light" || t === "dark" ? t : "system";
}

export function getDensity(): Density {
  return read("ket:density") === "compact" ? "compact" : "comfortable";
}

export function apply(theme = getTheme(), density = getDensity()) {
  const el = document.documentElement;
  el.classList.toggle("dark", theme === "dark" || (theme === "system" && dark()));
  el.classList.toggle("density-compact", density === "compact");
}

export function setTheme(theme: Theme) {
  write("ket:theme", theme);
  apply(theme);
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
