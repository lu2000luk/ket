import type { KetPlugin, Props } from "../types.ts";
import { cleanUrl } from "./url.ts";

type Shift = PerformanceEntry & { value: number; hadRecentInput: boolean };
type Timing = PerformanceEntry & { interactionId?: number };

const INTER_MAX = 1000;

/**
 * `$web_vitals` (02 §3.1): LCP, INP, CLS, TTFB and FCP from `PerformanceObserver`, one event per
 * page view. The load's view reports LCP, FCP and TTFB (LCP stops at the first input, as in
 * web-vitals) plus CLS and INP; each later SPA view (a `$pageview` the client captured) reports the
 * CLS and INP measured while it was shown. A view reports at its page hide or when the next view
 * starts; observing continues after a hide, so a tab that comes back reports again later with
 * what was measured since. Times are ms, CLS is unitless; unmeasured metrics are left out.
 */
export const vitalsPlugin: KetPlugin = (api) => {
  if (!api.autocapture.webVitals || typeof PerformanceObserver === "undefined") return;
  let url = cleanUrl(window.location.href);
  let hard = true;
  let lcpDone = false;
  let lcp: number | undefined;
  let fcp: number | undefined;
  // CLS: the largest session window (gaps < 1 s, windows <= 5 s), as web.dev defines it.
  let cls: number | undefined;
  let win = 0;
  let winStart = 0;
  let last = 0;
  // INP: longest duration per interaction; reported at the ~p98 (skip one per 50 interactions).
  let inter = new Map<number, number>();

  const handlers: Record<string, (e: PerformanceEntry) => void> = {
    "largest-contentful-paint": (e) => {
      if (!lcpDone) lcp = e.startTime;
    },
    paint: (e) => {
      if (e.name === "first-contentful-paint") fcp = e.startTime;
    },
    "layout-shift": (e) => {
      const s = e as Shift;
      if (s.hadRecentInput) return;
      if (win && s.startTime - last < 1000 && s.startTime - winStart < 5000) win += s.value;
      else {
        win = s.value;
        winStart = s.startTime;
      }
      last = s.startTime;
      cls = Math.max(cls ?? 0, win);
    },
    event: (e) => {
      const id = (e as Timing).interactionId;
      if (!id) return;
      lcpDone = true;
      // Bounded on long-lived pages: the oldest interaction is forgotten.
      if (!inter.has(id) && inter.size >= INTER_MAX)
        inter.delete(inter.keys().next().value as number);
      inter.set(id, Math.max(inter.get(id) ?? 0, e.duration));
    },
  };
  handlers["first-input"] = handlers.event;

  const observers: PerformanceObserver[] = [];
  for (const type of Object.keys(handlers)) {
    try {
      const o = new PerformanceObserver((l) => {
        for (const e of l.getEntries()) handlers[e.entryType]?.(e);
      });
      // durationThreshold is not in every lib.dom version; 40 ms matches web-vitals.
      o.observe({ type, buffered: true, durationThreshold: 40 } as PerformanceObserverInit);
      observers.push(o);
    } catch {
      // Entry type not supported by this browser: that metric is left out.
    }
  }

  /** Sends what the current view measured, then starts the next view's measurements. */
  const report = () => {
    for (const o of observers) for (const e of o.takeRecords()) handlers[e.entryType]?.(e);
    const p: Props = {};
    if (hard) {
      const nav = performance.getEntriesByType?.("navigation")[0] as
        | (PerformanceNavigationTiming & { activationStart?: number })
        | undefined;
      if (lcp !== undefined) p.$lcp = Math.round(lcp);
      if (fcp !== undefined) p.$fcp = Math.round(fcp);
      if (nav && nav.responseStart > 0)
        p.$ttfb = Math.round(Math.max(0, nav.responseStart - (nav.activationStart ?? 0)));
    }
    const durs = [...inter.values()].sort((a, b) => b - a);
    if (cls !== undefined) p.$cls = Math.round(cls * 1000) / 1000;
    if (durs.length)
      p.$inp = Math.round(durs[Math.min(durs.length - 1, Math.floor(durs.length / 50))]);
    lcpDone = true;
    if (Object.keys(p).length) {
      hard = false;
      api.capture("$web_vitals", { $current_url: url, ...p });
    }
    cls = undefined;
    win = 0;
    inter = new Map();
  };

  const offEvent = api.onEvent((e) => {
    const to = e.properties?.$current_url;
    // The load's own pageview has the load's URL; a pageview of another URL ends the shown view.
    if (e.event !== "$pageview" || typeof to !== "string" || to === url) return;
    report();
    hard = false;
    url = to;
  });
  const offHide = api.onHide(report);
  return () => {
    for (const o of observers) o.disconnect();
    offHide();
    offEvent();
  };
};
