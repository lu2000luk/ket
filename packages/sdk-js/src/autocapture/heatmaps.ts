import type { KetPlugin } from "../types.ts";
import { cleanUrl } from "./url.ts";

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
  // clientX is relative to the layout viewport without the scrollbar, as clientWidth is.
  const vw = () => document.documentElement.clientWidth || window.innerWidth;
  let pts: Point[] = [];
  let url = window.location.href;
  let width = vw();
  // Read at each click, so a flush after a navigation still reports the points' own page height.
  let height = 0;
  let recent: { t: number; x: number; y: number }[] = [];

  const flush = () => {
    if (pts.length)
      api.capture("$heatmap", {
        $current_url: cleanUrl(url),
        $viewport_width: width,
        $doc_height: height,
        $heatmap_points: pts,
      });
    pts = [];
    url = window.location.href;
    width = vw();
  };

  const onClick = (e: MouseEvent) => {
    if ((e.target as Element | null)?.closest?.("[data-ket-no-capture], .ket-no-capture")) return;
    // detail 0: a keyboard or scripted click, which has no position (it reads as 0,0).
    if (e.detail === 0) return;
    // A new page or breakpoint starts a new buffer, so points never mix pages or widths.
    if (window.location.href !== url || vw() !== width) flush();
    height = document.documentElement.scrollHeight;
    const t = api.now();
    // Same rule as `$rageclick`: within 1 s and 30 px (Euclidean).
    recent = recent.filter(
      (c) => t - c.t < RAGE_MS && Math.hypot(c.x - e.clientX, c.y - e.clientY) <= RAGE_PX,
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
