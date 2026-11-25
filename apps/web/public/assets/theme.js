// 08 §2.10: render-blocking, before first paint, no inline script. Mirrors src/lib/theme.ts apply().
try {
  const s = localStorage,
    e = document.documentElement,
    t = s.getItem("ket:theme"),
    b = s.getItem("ket:theme:base"),
    a = s.getItem("ket:theme:accent");
  if (t === "dark" || (t !== "light" && matchMedia("(prefers-color-scheme: dark)").matches))
    e.classList.add("dark");
  if (b) e.dataset.base = b;
  if (a) e.dataset.accent = a;
  if (s.getItem("ket:density") === "compact") e.classList.add("density-compact");
} catch (_) {}
