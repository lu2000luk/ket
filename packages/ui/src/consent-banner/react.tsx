// `@ket/ui/consent-banner/react`: <KetConsentBanner ket={ket} /> renders the custom element.

import { createElement, useEffect, useRef } from "react";
import { type ConsentLike, define, type KetConsentBanner as El } from "./element.ts";
import type { BannerConfig } from "./types.ts";

// defined before the first render, so the element is upgraded when React sets its properties
define();

export interface KetConsentBannerProps {
  /** The Ket client (`init(...)`). */
  ket?: ConsentLike | null;
  /** Overrides the env's banner config field by field. */
  config?: Partial<BannerConfig>;
  layout?: "bar" | "box" | "modal";
  locale?: string;
  /** Show even when a decision exists. */
  force?: boolean;
  /** `false`: no floating "Privacy settings" button (call `ket.consent.showSettings()` yourself). */
  settingsLink?: boolean;
  className?: string;
}

export function KetConsentBanner(p: KetConsentBannerProps) {
  const ref = useRef<El>(null);
  useEffect(() => {
    if (ref.current) ref.current.ket = p.ket ?? null;
  }, [p.ket]);
  useEffect(() => {
    if (ref.current) ref.current.config = p.config ?? null;
  }, [p.config]);
  return createElement("ket-consent-banner", {
    ref,
    class: p.className,
    ...(p.layout ? { layout: p.layout } : {}),
    ...(p.locale ? { locale: p.locale } : {}),
    ...(p.force ? { force: "" } : {}),
    ...(p.settingsLink === false ? { "settings-link": "off" } : {}),
  });
}
