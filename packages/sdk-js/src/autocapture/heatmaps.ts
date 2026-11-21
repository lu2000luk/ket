import type { KetPlugin } from "../types.ts";

/** `[x_pct_x10 (0..1000), y_px (document y), type (1 click, 2 rageclick)]` (02 §3.1). */
type Point = [number, number, number];

const MAX_POINTS = 200;
const FLUSH_MS = 10_000;
const RAGE_MS = 1000;
const RAGE_PX = 30;

/**
 * Heatmap points (02 §3.1, OD-13): every click, rage clicks as type 2, buffered per page and sent
 * as one `$heatmap` event every 10 s, at 200 points and on page hide. Coordinates only.
 */
export const heatmapsPlugin: KetPlugin = (api) => {
  if (!api.autocapture.heatmaps || typeof window === "undefined") return;
  let pts: Point[] = [];
  let url = window.location.href;
  let width = window.innerWidth;
  let recent: { t: number; x: number; y: number }[] = [];

  const flush = () => {
    if (pts.length)
      api.capture("$heatmap", {
        $current_url: url,
        $viewport_width: width,
        $doc_height: document.documentElement.scrollHeight,
        $heatmap_points: pts,
      });
    pts = [];
    url = window.location.href;
    width = window.innerWidth;
  };

  const onClick = (e: MouseEvent) => {
    if ((e.target as Element | null)?.closest?.("[data-ket-no-capture], .ket-no-capture")) return;
    // A new page or breakpoint starts a new buffer, so points never mix pages or widths.
    if (window.location.href !== url || window.innerWidth !== width) flush();
    const t = api.now();
    recent = recent.filter(
      (c) =>
        t - c.t < RAGE_MS &&
        Math.abs(c.x - e.clientX) <= RAGE_PX &&
        Math.abs(c.y - e.clientY) <= RAGE_PX,
    );
    recent.push({ t, x: e.clientX, y: e.clientY });
    const x = Math.min(1000, Math.max(0, Math.round((e.clientX / (width || 1)) * 1000)));
    pts.push([x, Math.max(0, Math.round(e.clientY + window.scrollY)), recent.length >= 3 ? 2 : 1]);
    if (pts.length >= MAX_POINTS) flush();
  };

  const opts = { capture: true, passive: true };
  document.addEventListener("click", onClick, opts);
  const timer = setInterval(flush, FLUSH_MS);
  const offHide = api.onHide(flush);
  return () => {
    document.removeEventListener("click", onClick, opts);
    clearInterval(timer);
    offHide();
  };
};
