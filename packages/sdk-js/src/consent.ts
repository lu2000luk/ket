import {
  CONSENT_AI_LOGGING,
  CONSENT_ANALYTICS,
  CONSENT_COOKIELESS,
  CONSENT_MARKETING,
  CONSENT_PERSONALIZATION,
  CONSENT_PRESENT,
  CONSENT_REPLAY,
} from "@ket/wire";
import type {
  ConsentBootstrap,
  ConsentMode,
  ConsentOptions,
  ConsentState,
  Purpose,
  PurposeState,
} from "./types.ts";
import { DAY } from "./util.ts";

/** 06 §5.3.1, in bit order. */
export const PURPOSES: Purpose[] = [
  "analytics",
  "marketing",
  "personalization",
  "replay",
  "ai_logging",
];
const BIT: Record<Purpose, number> = {
  analytics: CONSENT_ANALYTICS,
  marketing: CONSENT_MARKETING,
  personalization: CONSENT_PERSONALIZATION,
  replay: CONSENT_REPLAY,
  ai_logging: CONSENT_AI_LOGGING,
};

/** The bitmask of a recorded state: PRESENT plus the granted purposes (server SDKs, per event). */
export const purposeBits = (p: Partial<Record<Purpose, boolean>>): number =>
  PURPOSES.reduce((b, k) => (p[k] ? b | BIT[k] : b), CONSENT_PRESENT);

/** `$consent` record purposes: every purpose granted or denied. */
export const recorded = (p: Partial<Record<Purpose, boolean>>) =>
  Object.fromEntries(PURPOSES.map((k) => [k, p[k] ? "granted" : "denied"]));

/** A recorded decision. `at` -1: migrated from the legacy optIn/optOut flag (never re-prompts). */
export interface Decision {
  p: Record<Purpose, boolean>;
  at: number;
  /** The privacy-policy version it was given for. */
  pv?: string;
  /** The TCF string it came from (`source: "tcf"`), so a reload does not record it again. */
  tc?: string;
  /** Set by the app through the legacy `consent: "granted" | "denied"` option: never persisted or expired. */
  app?: true;
}

/** The mode in force: null while auto waits for the bootstrap, "unknown" when it failed (the edge decides). */
export type Resolved = ConsentMode | "unknown" | null;

export interface ConsentCore {
  state(p: Purpose): PurposeState;
  get(): ConsentState;
  /** The decision unless it expired or was given for another policy version. */
  live(): Decision | undefined;
  resolved(): Resolved;
  /** The event bitmask: PRESENT plus the granted purposes when a decision exists, else 0 (the edge derives). */
  bits(): number;
  decide(p: Record<Purpose, boolean>, tc?: string): Decision;
  /** Takes over a decision another tab stored; true when it changed. */
  adopt(): boolean;
  /** The decision to keep in localStorage (none for app decisions or other persistence). */
  persisted(): Decision | undefined;
  writeCookie(): void;
  resolve(b: ConsentBootstrap | null): void;
  boot(): ConsentBootstrap | null;
  policy(): string | undefined;
  /** The browser sends Global Privacy Control and it is respected. */
  gpc(): boolean;
  needsPrompt(): boolean;
}

export interface ConsentInit {
  o: ConsentOptions;
  h: string;
  ls: { get(k: string): string | null };
  psKey: string;
  persist: boolean;
  fixed: ConsentMode | null;
  /** The legacy app decision: true granted, false denied. */
  app: boolean | undefined;
  /** The cached bootstrap mode of an earlier load. */
  cached: ConsentMode | null;
  respectGpc: boolean | undefined;
  /** Cookieless right now (fixed, or switched by the bootstrap). */
  ck: () => boolean;
}

const all = (v: boolean) => Object.fromEntries(PURPOSES.map((p) => [p, v])) as Decision["p"];

export function createConsent(c: ConsentInit): ConsentCore {
  // cookieless stores nothing, not even the decision, unless the app chose a place for it
  const where = () => c.o.persistence ?? (c.persist && !c.ck() ? "localStorage" : "memory");
  const cookieName = `ket_consent_${c.h}`;
  let boot: ConsentBootstrap | null = c.o.bootstrap ?? null;
  let res: Resolved = c.fixed ?? c.cached;

  const stored = (): Decision | undefined => {
    try {
      const store = where();
      if (store === "cookie") {
        if (typeof document === "undefined") return undefined;
        const m = document.cookie.match(new RegExp(`(?:^|; )${cookieName}=([^;]+)`));
        return m ? (JSON.parse(decodeURIComponent(m[1])) as Decision) : undefined;
      }
      if (store === "memory") return undefined;
      const x = JSON.parse(c.ls.get(c.psKey) ?? "{}") as {
        cd?: Decision;
        dec?: "granted" | "denied";
      } | null;
      if (x?.cd?.p) return x.cd;
      return x?.dec ? { p: all(x.dec === "granted"), at: -1 } : undefined;
    } catch {
      return undefined;
    }
  };

  // a stored decision beats the app's legacy option
  let dec: Decision | undefined =
    stored() ?? (c.app === undefined ? undefined : { p: all(c.app), at: Date.now(), app: true });

  const policy = () => c.o.policyVersion ?? boot?.banner?.policy_version ?? undefined;
  const live = (): Decision | undefined => {
    if (!dec || dec.app || dec.at < 0) return dec;
    const pv = policy();
    if (pv && dec.pv !== pv) return undefined;
    const days = c.o.repromptDays ?? boot?.banner?.reprompt_days ?? 365;
    return Date.now() - dec.at > days * DAY ? undefined : dec;
  };
  const nav = () =>
    globalThis.navigator as
      | { globalPrivacyControl?: boolean; doNotTrack?: string | null }
      | undefined;
  const gpc = () => c.respectGpc !== false && nav()?.globalPrivacyControl === true;

  const state = (p: Purpose): PurposeState => {
    const ck = c.ck();
    if (ck && p !== "analytics") return "denied";
    if (p === "marketing" && gpc()) return "denied";
    const d = live();
    if (d) return d.p[p] ? "granted" : "denied";
    if (ck) return "granted";
    if (c.o.respectDNT && nav()?.doNotTrack === "1") return "denied";
    return res === "opt_out" || res === "unknown" ? "granted" : "pending";
  };
  const get = () => Object.fromEntries(PURPOSES.map((p) => [p, state(p)])) as ConsentState;

  return {
    state,
    get,
    live,
    resolved: () => res,
    bits() {
      let b = c.ck() ? CONSENT_COOKIELESS : 0;
      if (!live()) return b;
      b |= CONSENT_PRESENT;
      for (const p of PURPOSES) if (state(p) === "granted") b |= BIT[p];
      return b;
    },
    decide(p, tc) {
      const pv = policy();
      dec = { p, at: Date.now(), ...(pv ? { pv } : {}), ...(tc ? { tc } : {}) };
      return dec;
    },
    adopt() {
      if (where() === "memory") return false;
      const sd = stored();
      if (!sd || sd.at === dec?.at) return false;
      dec = sd;
      return true;
    },
    persisted: () => (dec && !dec.app && where() === "localStorage" ? dec : undefined),
    writeCookie() {
      if (where() !== "cookie" || !dec || dec.app || typeof document === "undefined") return;
      try {
        const secure = typeof location !== "undefined" && location.protocol === "https:";
        const days = c.o.repromptDays ?? boot?.banner?.reprompt_days ?? 365;
        // biome-ignore lint/suspicious/noDocumentCookie: the Cookie Store API is not universal yet
        document.cookie = `${cookieName}=${encodeURIComponent(JSON.stringify(dec))}; path=/; max-age=${days * 86_400}; SameSite=Lax${secure ? "; Secure" : ""}`;
      } catch {
        // No document: nothing to write.
      }
    },
    resolve(b) {
      if (b) boot = b;
      const m = b?.consent_mode;
      const known = m === "opt_in" || m === "opt_out" || m === "cookieless" ? m : null;
      // a failed refresh keeps the cached mode
      res = c.fixed ?? known ?? (res && res !== "unknown" ? res : "unknown");
    },
    boot: () => boot,
    policy,
    gpc,
    needsPrompt() {
      if (res === null || live()) return false;
      const show = boot?.banner?.show;
      return show ?? res === "opt_in";
    },
  };
}
