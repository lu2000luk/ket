import { vi } from "vitest";
import type { AutocaptureOptions, KetEvent, KetPluginApi } from "../src/types.ts";

/** A stand-in `KetPluginApi` with every autocapture switch on unless overridden. */
export const fakeApi = (switches: Partial<AutocaptureOptions> = {}) => {
  const hides = new Set<() => void>();
  const events = new Set<(e: KetEvent) => void>();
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
      outboundLinks: true,
      downloads: true,
      scrollDepth: true,
      deadClicks: true,
      ...switches,
    },
    capture: vi.fn(),
    onHide(cb: () => void) {
      hides.add(cb);
      return () => void hides.delete(cb);
    },
    onEvent(cb: (e: KetEvent) => void) {
      events.add(cb);
      return () => void events.delete(cb);
    },
    now: () => t,
    state: () => ({
      host: "https://ket.test",
      key: "ket_pk_fake",
      consent: "granted" as const,
      consentBits: 0,
      anonymousId: "anon_1",
      appUserId: null,
      sessionId: "0193f1c2-0000-7000-8000-000000000000",
      activeFlags: {},
    }),
    log: () => {},
  } satisfies KetPluginApi;
  return {
    api,
    hide: () => {
      for (const cb of [...hides]) cb();
    },
    /** Delivers an accepted event to `onEvent` listeners (as the core does). */
    emit: (e: Partial<KetEvent> & { event: string }) => {
      for (const cb of [...events]) cb({ ts: t, anonymous_id: "anon_1", ...e } as KetEvent);
    },
    hideCount: () => hides.size,
    advance: (ms: number) => {
      t += ms;
    },
  };
};
