import { vi } from "vitest";
import type { AutocaptureOptions, KetPluginApi } from "../src/types.ts";

/** A stand-in `KetPluginApi` with every autocapture switch on unless overridden. */
export const fakeApi = (switches: Partial<AutocaptureOptions> = {}) => {
  const hides = new Set<() => void>();
  let t = 1000;
  const api = {
    ket: {} as KetPluginApi["ket"],
    options: { host: "https://ket.test" },
    autocapture: {
      pageviews: true,
      clicks: true,
      forms: true,
      rageClicks: true,
      heatmaps: true,
      webVitals: true,
      ...switches,
    },
    capture: vi.fn(),
    onHide(cb: () => void) {
      hides.add(cb);
      return () => void hides.delete(cb);
    },
    now: () => t,
  } satisfies KetPluginApi;
  return {
    api,
    hide: () => {
      for (const cb of [...hides]) cb();
    },
    hideCount: () => hides.size,
    advance: (ms: number) => {
      t += ms;
    },
  };
};
