import type { KetPlugin } from "../types.ts";
import { heatmapsPlugin } from "./heatmaps.ts";
import { interactionsPlugin } from "./interactions.ts";
import { pageviewsPlugin } from "./pageviews.ts";
import { vitalsPlugin } from "./vitals.ts";

/** The lazy autocapture chunk: installs one sub-plugin per enabled `autocapture` switch. */
export const autocapture: KetPlugin = (api) => {
  const a = api.autocapture;
  const offs: (() => void)[] = [];
  const add = (off: ReturnType<KetPlugin>) => off && offs.push(off);
  if (typeof window === "undefined") return;
  if (a.pageviews) add(pageviewsPlugin(api));
  if (a.clicks || a.rageClicks || a.forms || a.outboundLinks || a.downloads || a.deadClicks)
    add(interactionsPlugin(api));

  if (a.heatmaps) add(heatmapsPlugin(api));
  if (a.webVitals) add(vitalsPlugin(api));
  return () => {
    for (const off of offs.splice(0)) off();
  };
};
