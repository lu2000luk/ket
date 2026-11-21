import type { KpkEvent, Props } from "@ket/wire";

export type { Props };
/** A logical event in the JSON batch shape (02 §2.1); what `beforeSend` sees and may redact. */
export type KetEvent = KpkEvent;

export type FlagValue = boolean | string | number | null | { [k: string]: unknown } | unknown[];

export interface EvaluationDetails<T = FlagValue> {
  key: string;
  value: T;
  variant?: string;
  reason: string;
  reasonDetail?: string;
  ruleId?: string;
  flagVersion?: number;
  /** FLAG_NOT_FOUND, TYPE_MISMATCH, NOT_READY, or the code Ket answered (packages/flag-vectors). */
  errorCode?: string;
  /** The flag's id (`$flag_id`), when Ket sends it. */
  flagId?: string;
  /** Set when the serving rule is an experiment's (`$experiment_id`). */
  experimentId?: string;
}

/** The evaluation context of 05 §19 (camelCase: SDK data). */
export interface EvalContext {
  user?: { appId?: string; anonymousId?: string; props?: Record<string, unknown> };
  group?: Record<string, { id: string; props?: Record<string, unknown> }>;
  device?: Record<string, unknown>;
  app?: { version?: string; build?: string };
  ctx?: Record<string, unknown>;
  stickyAssignments?: Record<string, string>;
}

/**
 * What a server `flags.bootstrap()` returns (05 §6.5, §19): JSON-serializable, passed as is to the
 * browser's `bootstrap` option. `enum` is the member list of enum flags (R-14).
 */
export interface KetBootstrap {
  version: number;
  /** Of the context's anonymous id and app user id; the browser re-evaluates when its own differs. */
  contextHash: string;
  anonymousId?: string;
  appUserId?: string;
  flags: Record<string, EvaluationDetails<FlagValue> & { enum?: string[] }>;
}

/** 05 §19, plus `refresh` for explicit re-evaluation. */
export interface KetFlagsClient {
  /** Resolves once the first values are in (bootstrap, cache or a remote evaluation, or its failure). */
  ready(): Promise<void>;
  /** Logs an exposure. */
  isEnabled(key: string, defaultValue?: boolean): boolean;
  /** Logs an exposure. */
  getValue<T extends FlagValue>(key: string, defaultValue: T): T;
  /** Logs an exposure. */
  getDetails<T extends FlagValue>(key: string, defaultValue: T): EvaluationDetails<T>;
  /** Integer flags (R-14); a non-integer value gives the default (errorCode TYPE_MISMATCH). Logs an exposure. */
  getInt(key: string, defaultValue: number): number;
  /** Enum flags (R-14); a value outside the flag's members gives the default (TYPE_MISMATCH). Logs an exposure. */
  getEnum<T extends string>(key: string, defaultValue: T): T;
  /**
   * Remote config (05 §9): a json flag's object (or array, when the default is one); anything else gives
   * the default (TYPE_MISMATCH). Logs an exposure (configs track none unless the flag enables it).
   */
  getConfig<T extends object>(key: string, defaultValue: T): T;
  /** No exposure. `kind` applies the `getInt` / `getEnum` / `getConfig` checks. */
  peek<T extends FlagValue>(key: string, defaultValue: T, kind?: "int" | "enum" | "config"): T;
  /** No exposure. */
  getAll(): Record<string, EvaluationDetails<FlagValue>>;
  onChange(key: string | "*", cb: (d: EvaluationDetails<FlagValue>) => void): () => void;
  /** Dev and test only. */
  setOverrides(local: Record<string, FlagValue>): void;
  /** Re-evaluates remotely now. */
  refresh(): Promise<void>;
}

export interface AutocaptureOptions {
  pageviews?: boolean;
  clicks?: boolean;
  forms?: boolean;
  rageClicks?: boolean;
  heatmaps?: boolean;
  webVitals?: boolean;
}

export interface KetOptions {
  /** Required: there is no default Ket domain (OD-75). One host serves /i, /c and /ai. */
  host: string;
  persistence?: "indexeddb" | "localStorage" | "memory" | "none";
  cookieless?: boolean;
  /** Default "auto"; see the README for how it resolves today. */
  consent?: "auto" | "granted" | "pending" | "denied";
  /** Clear the marketing consent bit when the browser sends Global Privacy Control. Default true. */
  respectGpc?: boolean;
  /** Read by the autocapture plugin (stage 2); the core only passes it on. */
  autocapture?: boolean | AutocaptureOptions;
  /** 5..240, default 30. */
  sessionIdleMinutes?: number;
  /** Events that trigger a send. Default 20. */
  flushAt?: number;
  /** Default 10_000. */
  flushIntervalMs?: number;
  appVersion?: string;
  /** Client slug, e.g. "web". */
  client?: string;
  /** Plain values, or a server `flags.bootstrap()` blob (`KetBootstrap`). */
  bootstrap?: {
    anonymousId?: string;
    appUserId?: string;
    version?: number;
    contextHash?: string;
    /** Plain values, or the `flags` of a server `bootstrap()` payload (05 §6.5). */
    flags?: Record<string, FlagValue | EvaluationDetails<FlagValue>>;
  };
  /** Runs last, for redaction; return null to drop the event. */
  beforeSend?: (e: KetEvent) => KetEvent | null;
  /** Default "kpk". */
  wire?: "kpk" | "json";
  debug?: boolean;
  /** The Ket user token for the identified user (01 §4.7). */
  userToken?: string;
  /** Called to mint a fresh user token when none is set or the current one is about to expire. */
  getUserToken?: () => string | Promise<string>;
  plugins?: KetPlugin[];
}

export interface CaptureOptions {
  uuid?: string;
  ts?: number;
  set?: Props;
  setOnce?: Props;
}

export interface Ket {
  track(event: string, properties?: Props, opts?: CaptureOptions): void;
  identify(appUserId: string, set?: Props, setOnce?: Props, opts?: { userToken?: string }): void;
  alias(newId: string, previousId?: string): void;
  group(type: string, key: string, properties?: Props): void;
  page(properties?: Props): void;
  setUserProperties(set?: Props, setOnce?: Props, unset?: string[]): void;
  register(props: Props): void;
  unregister(key: string): void;
  /** Call on logout: new anonymous id and session, no app user (OD-41). */
  reset(): void;
  optIn(): void;
  optOut(): void;
  hasOptedOut(): boolean;
  /** Sends everything queued; resolves when the queue is empty or sending is blocked. */
  flush(): Promise<void>;
  /** Flushes, then stops timers and listeners. */
  shutdown(): Promise<void>;
  debug(on?: boolean): void;
  /** Sets the Ket user token for the current user (also `identify(..., { userToken })`). */
  setUserToken(token: string | null): void;
  readonly anonymousId: string;
  readonly appUserId: string | null;
  /** "ses_…" */
  readonly sessionId: string;
  readonly flags: KetFlagsClient;
  ai: {
    headers(opts?: { conversationId?: string }): Record<string, string>;
  };
  /** Installs a plugin now (autocapture is one); returns an uninstall function. */
  use(plugin: KetPlugin): () => void;
  /** Set by the crash plan; `<KetErrorBoundary>` calls it when present. */
  captureException?(error: unknown, props?: Props): void;
}

/**
 * What a plugin gets. `capture` accepts `$`-prefixed built-in names, which `track` rejects;
 * `onHide` callbacks run before the queue is flushed on page hide.
 */
export interface KetPluginApi {
  readonly ket: Ket;
  readonly options: Readonly<KetOptions>;
  /** Normalized `options.autocapture`: every switch resolved, all false when it is off. */
  readonly autocapture: Required<AutocaptureOptions>;
  capture(event: string, properties?: Props, opts?: CaptureOptions): void;
  onHide(cb: () => void): () => void;
  /** Current time for events; same clock as the queue. */
  now(): number;
}
// biome-ignore lint/suspicious/noConfusingVoidType: a plugin may return nothing
export type KetPlugin = (api: KetPluginApi) => void | (() => void);
