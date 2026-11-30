// 08 §2.10: render-blocking, before first paint, no inline script. Mirrors src/lib/theme.ts apply(): the mode picks
// the light or dark theme; a personal theme's derived variables are cached in `ket:theme:<slot>:css`.
try {
  const s = localStorage,
    e = document.documentElement,
    t = s.getItem("ket:theme"),
    d = t === "dark" || (t !== "light" && matchMedia("(prefers-color-scheme: dark)").matches),
    v = s.getItem(d ? "ket:theme:dark:css" : "ket:theme:light:css");
  if (d) e.classList.add("dark");
  if (v) e.style.cssText = v;
  if (s.getItem("ket:density") === "compact") e.classList.add("density-compact");
} catch (_) {}
