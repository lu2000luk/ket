// The consent shapes of @ket/js (06 §5.3.1, §5.3.5), restated here because @ket/js depends on @ket/ui.
// Keep in step with packages/sdk-js/src/types.ts (the tests check a real @ket/js client against them).
import type { Look } from "../look.ts";

export type Purpose = "analytics" | "marketing" | "personalization" | "replay" | "ai_logging";
export type PurposeState = "granted" | "denied" | "pending";
export type ConsentState = Record<Purpose, PurposeState>;

export interface ConsentMeta {
  source?: "banner" | "api" | "settings" | "tcf";
  bannerVersion?: string;
}

/** The env's banner config as `/f/v1/bootstrap` returns it. */
export interface BannerConfig {
  layout: "bar" | "box" | "modal";
  purposes: Purpose[];
  texts: Record<string, Record<string, string>>;
  default_locale: string;
  links: Partial<Record<"privacy_policy" | "cookie_policy" | "imprint", string>>;
  show_only_opt_in: boolean;
  policy_version: string | null;
  reprompt_days: number;
  version: string;
  /** False only under `show_only_opt_in` outside opt_in regions. */
  show: boolean;
  /** The env's widget look (colors, radius, font, z-index, variables); a `config.look` in code wins. */
  look?: Look | null;
}
