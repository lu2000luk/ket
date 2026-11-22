// 08 §2.10: render-blocking, before first paint, no inline script. Mirrors src/lib/theme.ts apply().
try {
  const s = localStorage,
    e = document.documentElement,
    t = s.getItem("ket:theme");
  if (t === "dark" || (t !== "light" && matchMedia("(prefers-color-scheme: dark)").matches))
    e.classList.add("dark");
  if (s.getItem("ket:density") === "compact") e.classList.add("density-compact");
} catch (_) {}
