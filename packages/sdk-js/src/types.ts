import type { FeedbackClient, Look, OpenOptions, WidgetOptions } from "@ket/ui/feedback";
import type { SurveyDef, SurveyOptions } from "@ket/ui/survey";
import type { KpkEvent, Props } from "@ket/wire";

export type {
  FeedbackConfig,
  FeedbackInput,
  FeedbackLinks,
  FeedbackResult,
  Look as WidgetLook,
  OpenOptions as FeedbackOpenOptions,
  WidgetOptions as FeedbackWidgetOptions,
} from "@ket/ui/feedback";
export type {
  Answers as SurveyAnswers,
  SurveyDef,
  SurveyOptions,
  SurveyQuestion,
} from "@ket/ui/survey";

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
  /** The policy model that decided a `policy` rule's result (`$policy_model`). */
  policyModel?: number;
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
  /** `track: false`: exposure tracking is off for that flag. */
  flags: Record<string, EvaluationDetails<FlagValue> & { enum?: string[]; track?: boolean }>;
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
  /** `getDetails` without the exposure. */
  peekDetails<T extends FlagValue>(key: string, defaultValue: T): EvaluationDetails<T>;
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
  /** `$outbound_click` for links to another host. */
  outboundLinks?: boolean;
  /** `$file_download` for links with `download` or a file extension. */
  downloads?: boolean;
  /** `$scroll_depth` at 25/50/75/100 % of each page, once per page, on scroll. */
  scrollDepth?: boolean;
  /** `$dead_click`: a click on an interactive element with no DOM change or navigation within 2.5 s. */
  deadClicks?: boolean;
}

/** Crash capture (06 §2.1); `true` (the default) is every default switch on. */
export interface CrashOptions {
  /** `window.onerror` and `unhandledrejection`. Default true. */
  globalHandlers?: boolean;
  /** Also report `console.error` calls as crashes (level error). Default false. */
  consoleErrors?: boolean;
  /** Breadcrumbs: clicks, navigation, console, fetch/XHR status. Default true; the last 100 are kept. */
  breadcrumbs?: boolean;
  /** Share of crashes sent, 0..1. Default 1. */
  sampleRate?: number;
  /** Crashes whose `Type: message` matches (substring or RegExp) are not sent. */
  ignoreErrors?: (string | RegExp)[];
  /** Runs last on the `ket.crash` item; return null to drop it. */
  beforeSend?: (crash: KetCrash) => KetCrash | null;
}

export interface CrashFrame {
  function?: string;
  abs_path?: string;
  lineno?: number;
  colno?: number;
  in_app?: boolean;
}

export interface Breadcrumb {
  ts: number;
  type: "navigation" | "http" | "click" | "console" | "log" | "ui" | "custom" | "event";
  category?: string;
  level?: "debug" | "info" | "warning" | "error";
  message?: string;
  data?: Props;
}

/** The `ket.crash` item of 06 §2.2.2 as the browser builds it. */
export interface KetCrash {
  event_id: string;
  timestamp: number;
  platform: "javascript";
  level: "debug" | "info" | "warning" | "error" | "fatal";
  handled: boolean;
  release?: string;
  dist?: string;
  environment?: string;
  client?: string;
  fingerprint?: string[];
  exception?: {
    type: string;
    value: string;
    mechanism: { type: string; handled: boolean };
    stacktrace?: { frames: CrashFrame[] };
  }[];
  message?: string;
  breadcrumbs: Breadcrumb[];
  contexts: Record<string, Props>;
  tags: Record<string, string>;
  extra: Props;
  request?: { url: string };
  user?: { app_user_id?: string; anonymous_id?: string };
  session_id?: string;
}

export interface KetOptions {
  /** Required: there is no default Ket domain (OD-75). One host serves /i, /c and /ai. */
  host: string;
  persistence?: "indexeddb" | "localStorage" | "memory" | "none";
  cookieless?: boolean;
  /**
   * Consent (06 §5.3): `ConsentOptions`, or the legacy shorthand: "auto" (default, by region),
   * "pending" (opt_in), "granted" / "denied" (the app decided, every purpose; never persisted).
   */
  consent?: "auto" | "granted" | "pending" | "denied" | ConsentOptions;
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
  /**
   * A cookie that mirrors the anonymous id (written on init and `reset()` once storage is allowed,
   * removed on opt-out), e.g. `ket_aid` of `@ket/next`: a server render then bootstraps flags for
   * the browser's own unit. `<KetNextProvider>` sets it to `ket_aid`.
   */
  anonymousIdCookie?: string;
  /** Runs last, for redaction; return null to drop the event. */
  beforeSend?: (e: KetEvent) => KetEvent | null;
  /**
   * Share of sessions whose events are sent, 0..1 (default 1), decided per session id. Identity
   * events (`$identify`, `$create_alias`, `$set`, `$groupidentify`, `$opt_in`) are always sent;
   * sampled events carry `$sample_rate`.
   */
  sampleRate?: number;
  /** Crash capture (lazy chunk). Default true; with `false`, `captureException` still reports. */
  crashes?: boolean | CrashOptions;
  /**
   * Zero-config tracing (21 §6.2): on when the env's tracing settings say so. `false` disables it whatever the env
   * says; an object turns off parts (`{fetch: false}`) or names the service.
   */
  tracing?: boolean | TracingOptions;
  /** The crash `release`, e.g. "web@1.4.2"; default `appVersion`. */
  release?: string;
  /** The crash `dist` (build id). */
  dist?: string;
  /** Sent with crashes as their `environment` tag, e.g. "production". */
  environment?: string;
  flags?: {
    /** While opted out, make no flag requests and answer every read with the default (reason DISABLED). */
    disableWhenOptedOut?: boolean;
  };
  /** Default "kpk". */
  wire?: "kpk" | "json";
  debug?: boolean;
  /** The Ket user token for the identified user (01 §4.7). */
  userToken?: string;
  /** Called to mint a fresh user token when none is set or the current one is about to expire. */
  getUserToken?: () => string | Promise<string>;
  plugins?: KetPlugin[];
  /** Feedback (06 §3.1). */
  feedback?: {
    /** Options of the widget `ket.feedback.open()` shows; with `trigger` the floating button is added at init. */
    widget?: WidgetOptions;
    /** Open the crash report dialog after each unhandled crash (opt-in). */
    crashDialog?: boolean;
  };
  /** In-app surveys (06 §3.5). */
  surveys?: {
    /** Check once after init and show the survey this user may see (identify first when you know the user). */
    auto?: boolean;
    /** Options of every survey `ket.surveys.show()` renders. */
    widget?: SurveyOptions;
  };
  /** In-app messages (05 §11.6), rendered by the lazy `@ket/js/in-app` chunk. */
  messages?: KetMessagesOptions;
  /**
   * Custom UIs of the UI Kit (19 §7): `true` (or options) fetches the env's UI descriptors once after init (a
   * lazy chunk); bound UIs download only when they are about to show. A custom consent banner shows by itself
   * when a decision is needed (`auto: false` leaves that to you).
   */
  ui?: boolean | UiOptions;
  /** A CSP nonce for the `<link rel="modulepreload">` tags of custom UIs (19 §7.3). */
  nonce?: string;
  /**
   * `forgetMe()` (06 §5.3.2): ask your backend to file the erasure request (`dsr.create` needs a
   * `ket_sk_`); called before the local wipe.
   */
  onForgetMe?: (ids: { anonymousId: string; appUserId: string | null }) => void | Promise<void>;
}

/** `options.ui` (19 §7). */
export interface UiOptions {
  /** Show a bound custom consent banner when `consent.needsPrompt` (default true). */
  auto?: boolean;
  /** Load and mount must finish within this many ms, else the built-in UI shows (default 3000). */
  timeoutMs?: number;
  /** How long a `props: "script"` UI waits for `POST /f/v1/ui/props` before its static props stand (default 1500). */
  propsTimeoutMs?: number;
  /** Tests: imports an entry URL instead of `import()`. */
  importer?: (url: string) => Promise<UiModule>;
  /** Tests: preloads a module URL with its SRI instead of `<link rel="modulepreload">`. */
  preload?: (url: string, integrity: string | undefined) => Promise<void>;
}

/** What `/f/v1/evaluate` with `include: ["ui"]` returns per bound slot (19 §7.1). */
export interface UiDescriptor {
  id: string;
  kind: string;
  v: string;
  rt?: string | null;
  js: string;
  css?: string;
  sri: { js?: string; css?: string | null };
  /** The static module graph: `[file, sri]`, preloaded with integrity. */
  pre: [string, string | undefined][];
  sandbox: "shadow" | "iframe";
  prefetch: "eager" | "idle" | "intent" | "show";
  props: "static" | "script";
  modal?: boolean;
  motion?: { enter?: string; exit?: string };
  variant?: string;
  data?: Record<string, unknown>;
  /** The chosen locale's strings file `[file, sri]`. */
  str?: [string, string];
  locale?: string;
  dir?: "ltr" | "rtl";
  /** Shown through a preview link: no events. */
  preview?: boolean;
}

/** A compiled UI entry module. */
export interface UiModule {
  default: unknown;
  __ket_mount?: (
    ui: unknown,
    o: Record<string, unknown>,
  ) => {
    update(p: Record<string, unknown>): void;
    unmount(): Promise<void>;
  };
}

// biome-ignore lint/suspicious/noExplicitAny: actions take any arguments the UI passes
export type UiAction = (...args: any[]) => unknown;

export interface UiShowOptions {
  /** The kind's props (19 §3), over the variant's `data`. */
  props?: Record<string, unknown>;
  actions?: Record<string, UiAction>;
  /** Shows the built-in UI: no custom UI is bound, or it failed (`$ui_failed`). */
  fallback?: () => unknown;
  /** Where the UI mounts (default `document.body`). */
  target?: Element;
  /** Actions after which the UI closes (default `dismiss`, `close`). */
  closeOn?: string[];
  /** Show this descriptor instead of the slot's (a served survey's own template, 19 §9.2). */
  descriptor?: UiDescriptor;
}

export interface UiHandle {
  /** False when the built-in fallback shows. */
  readonly custom: boolean;
  update(props: Record<string, unknown>): void;
  close(): Promise<void>;
}

/** `ket.ui`: custom UIs (19 §7), a lazy chunk; inert until `options.ui` is set. */
export interface KetUi {
  /** Resolves once the descriptors arrived (or failed). */
  ready(): Promise<void>;
  /** The descriptor of `slot` (`survey:srv_…` falls back to `survey`), or null: the built-in UI shows. */
  descriptor(slot: string): UiDescriptor | null;
  /** Downloads a slot's files (once; immutable). */
  prefetch(slot: string): Promise<void>;
  /** The UI may show soon: `eager` and `idle` (in `requestIdleCallback`) slots prefetch. */
  eligible(slot: string): void;
  /** `intent` prefetch: hover or focus on `el` downloads the slot's files; returns the unsubscribe. */
  intent(el: Element, slot: string): () => void;
  /** Mounts the slot's custom UI, or calls `fallback`. */
  show(slot: string, o?: UiShowOptions): Promise<UiHandle>;
  /** Downloads and imports a descriptor's module (a survey kit, 19 §9.2); undefined for an iframe item. */
  load(d: UiDescriptor): Promise<UiModule | undefined>;
  /** Fetches the descriptors again (after `identify`, for variants). */
  refresh(): Promise<void>;
}

/** `ket.feedback`: `send` and `config` (06 §3.1, §3.6) and the widget (a lazy chunk, `@ket/ui`). */
export interface KetFeedback extends FeedbackClient {
  /** Shows the widget (a no-op while it is open). */
  open(o?: OpenOptions): Promise<void>;
  close(): void;
}

/** `ket.surveys`: in-app surveys (06 §3.5), rendered by `@ket/ui/survey` (a lazy chunk). */
export interface KetSurveys {
  /** The survey this user may see now (at most one; being served starts the user's cooldown), or null. */
  check(): Promise<SurveyDef | null>;
  /**
   * Shows `survey`, or the one `check()` finds; resolves true when one is shown. The answers are sent as a
   * `ket.feedback` item with source `survey`.
   */
  show(survey?: SurveyDef | null, o?: SurveyOptions): Promise<boolean>;
  /** Removes the survey on screen. */
  close(): void;
}

/** What an in-app message's SDK trigger listens for; `where` is KIR over `ctx`, `device` and `app` (05 §11.6). */
export interface InAppTrigger {
  event?: string;
  screen?: string;
  /** A path glob (`*` matches any run of characters), checked on each page view. */
  url?: string;
  flag?: string;
  variant?: string;
  manual?: boolean;
  where?: unknown;
  regex?: Record<string, string>;
}

/** An in-app message as Ket serves it (05 §11.6, §19). */
export interface InAppMessage {
  id: string;
  key: string;
  version: number;
  kind: "banner" | "modal" | "slide_in" | "tooltip" | "fullscreen" | "survey" | "custom";
  /** Kind "custom": the app's own JSON. */
  content: Record<string, unknown>;
  /** Kind "survey": the srv_ to show with the shared survey renderer (`surveyDef` is its definition). */
  survey?: string;
  surveyDef?: SurveyDef;
  priority: number;
  delayMs?: number;
  trigger?: InAppTrigger;
  /** The `variants_flag` variant whose content was served. */
  variant?: string;
  /** `frequency.dismiss_forever`: once dismissed it never shows again (also remembered on the device). */
  dismissForever?: boolean;
  /** Inbox entries: when it was put there and whether it was shown since. */
  inbox?: { at: number; read: boolean };
}

export interface KetMessagesOptions {
  /** Load the in-app chunk at init and show messages as their triggers fire (else on first `ket.messages` use). */
  auto?: boolean;
  /** Default "auto" (follows `prefers-color-scheme`); a message's `content.theme` wins. */
  colorScheme?: "light" | "dark" | "auto";
  /** Where message hosts go (default `document.body`). */
  container?: HTMLElement;
  /** CSS variables set on each message host (`--ket-iam-accent`, `--ket-iam-bg`, ...). */
  theme?: Record<string, string>;
  /** Options of the survey widget for kind "survey". */
  survey?: SurveyOptions;
}

/** `ket.messages` (05 §19): in-app messages and the inbox. */
export interface KetMessagesClient {
  /** Called before Ket renders; return false to render it yourself (kind "custom" always comes here). */
  onMessage(cb: (m: InAppMessage) => boolean | void): () => void;
  /** Shows the eligible message `key` now (trigger `{"manual": true}`, or any eligible one); true when shown. */
  show(key: string): Promise<boolean>;
  /** Shows a message you hold (e.g. an inbox entry) with Ket's renderer; true when shown. */
  open(m: InAppMessage): Promise<boolean>;
  /** The `$inbox` list filled by journey `in_app` nodes, newest first. */
  inbox(): Promise<InAppMessage[]>;
  /** The messages eligible now (the SDK still checks each trigger). */
  eligible(): Promise<InAppMessage[]>;
  /** Asks Ket again which messages are eligible (identity changes do this by themselves). */
  refresh(): Promise<void>;
  /** For self-rendered messages: report the impression, a click (button index) and a dismissal. */
  shown(id: string): void;
  clicked(id: string, button?: number): void;
  dismissed(id: string): void;
}

/** The crash report dialog: the widget pre-linked to a crash. */
export interface ReportDialogOptions extends Omit<OpenOptions, "mode"> {
  /** The crash's event id or `crs_…` id; default the last crash this page sent. */
  crashId?: string;
}

/** 06 §5.3.1, bits 0..4 of the consent bitmask. */
export type Purpose = "analytics" | "marketing" | "personalization" | "replay" | "ai_logging";
export type PurposeState = "granted" | "denied" | "pending";
export type ConsentState = Record<Purpose, PurposeState>;
export type ConsentMode = "opt_in" | "opt_out" | "cookieless";

export interface ConsentOptions {
  /** Default "auto": the mode of the visitor's region, from `GET /f/v1/bootstrap`. */
  mode?: "auto" | ConsentMode;
  /** Default true: marketing is denied while the browser sends Global Privacy Control. */
  respectGPC?: boolean;
  /** Default false: Do Not Track denies every purpose until the user decides. */
  respectDNT?: boolean;
  /** Read the IAB TCF v2 CMP (`__tcfapi`): purposes 1+8/9 → analytics, 1+7 → marketing, 1+10 → personalization. */
  tcf?: boolean;
  /** Mirror decisions to Google Consent Mode v2 (`gtag('consent', 'update', …)` or `dataLayer`). */
  googleConsentMode?: boolean;
  /** Where the decision itself is kept (strictly necessary). Default localStorage; memory when storage is off. */
  persistence?: "localStorage" | "cookie" | "memory";
  /** The privacy-policy version recorded with each decision; a decision for another version re-prompts. */
  policyVersion?: string;
  /** A decision older than this many days re-prompts. Default the banner config's, else 365. */
  repromptDays?: number;
  /** A server-rendered `/f/v1/bootstrap` answer (`@ket/next`): skips the request. */
  bootstrap?: ConsentBootstrap;
}

export interface ConsentMeta {
  source?: "banner" | "api" | "settings" | "tcf";
  bannerVersion?: string;
}

/** The env's banner config (06 §5.3.5) as `/f/v1/bootstrap` returns it. */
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
  /** The env's widget look from the dashboard's widget studio. */
  look?: Look | null;
}

export interface ConsentBootstrap {
  consent_region: string | null;
  consent_mode: ConsentMode;
  gpc?: boolean;
  banner?: BannerConfig;
  /** The env's zero-config tracing settings (21 §6.1); only `enabled: false` while off. */
  tracing?: TracingSettings;
}

/** One switch per browser instrumentation (21 §6.2). */
export interface TracingSwitches {
  page_load?: boolean;
  fetch?: boolean;
  xhr?: boolean;
  routes?: boolean;
  vitals?: boolean;
  interactions?: boolean;
  long_tasks?: boolean;
  resources?: boolean;
}

/** The env tracing settings delivered on `GET /f/v1/bootstrap` (21 §6.1). */
export interface TracingSettings {
  enabled: boolean;
  sample?: number;
  /** Origins whose requests get `traceparent`: "self", "https://api.example.com", "https://*.example.com". */
  propagate_origins?: string[];
  browser?: TracingSwitches;
  event_trace_ids?: boolean;
  /** Default `service.name`: the key's client slug. */
  service?: string | null;
  /** The OTLP traces path on the host. */
  otlp?: string;
}

/** `init(key, {tracing})`: parts to turn off, and the resource's service name. */
export interface TracingOptions extends TracingSwitches {
  service?: string;
}

export interface KetConsent {
  get(): ConsentState;
  /** Records a decision (`$consent` proof record); unnamed purposes keep their granted/denied state. */
  set(update: Partial<Record<Purpose, boolean>>, meta?: ConsentMeta): void;
  grantAll(meta?: ConsentMeta): void;
  denyAll(meta?: ConsentMeta): void;
  /** Called after every change; returns unsubscribe. Also dispatched as `ket:consent` on window. */
  onChange(cb: (s: ConsentState) => void): () => void;
  /** Opens the banner's settings layer (`ket:consent-settings` on window) so withdrawing is as easy as giving. */
  showSettings(): void;
  /** From the bootstrap, e.g. "DE", "US-CA"; null when unknown or not resolved yet. */
  readonly region: string | null;
  /** The mode that applies; null until the region is resolved (auto). */
  readonly mode: ConsentMode | null;
  /** Resolves once the mode is known (bootstrap answered or failed). */
  readonly ready: Promise<void>;
  /** True while there is no valid decision and the banner should ask (re-prompt included). */
  readonly needsPrompt: boolean;
  readonly banner: BannerConfig | null;
  /** The decision time (epoch ms), or null. */
  readonly decidedAt: number | null;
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
  /** `setUserProperties(undefined, props)`. */
  setOnce(props: Props): void;
  /** Removes user properties. */
  unset(keys: string[]): void;
  /** Super properties: sent with every event, persisted. */
  register(props: Props): void;
  /** Like `register`, without overwriting keys already registered. */
  registerOnce(props: Props): void;
  unregister(key: string): void;
  readonly superProperties: Readonly<Props>;
  /** The groups set with `group()`: type → key. */
  readonly groups: Readonly<Record<string, string>>;
  /** Forgets every group, or the one of `type`. */
  resetGroups(type?: string): void;
  /** Call on logout: new anonymous id and session, no app user (OD-41). */
  reset(): void;
  optIn(): void;
  optOut(): void;
  hasOptedOut(): boolean;
  /** True after `optIn()` (or with `consent: "granted"`). */
  hasOptedIn(): boolean;
  /** Per-purpose consent (06 §5.3.2). `ket.consent.get().analytics` is the old state string. */
  readonly consent: KetConsent;
  /**
   * Local wipe (queue, identity, session, flags cache) after `onForgetMe` asked the backend to erase
   * the user; the consent decision stays (it is strictly necessary).
   */
  forgetMe(): Promise<void>;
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
  /** `{"x-ket-session": sessionId}`, so backend events join this session (02 §3.2). */
  sessionHeaders(): Record<string, string>;
  readonly flags: KetFlagsClient;
  /** Computed values (02 §11): reads and change delivery over `/c/v1` (lazy chunk). */
  computed: KetComputed;
  ai: {
    headers(opts?: { conversationId?: string }): Record<string, string>;
    /** One `$ai_interaction` event (04 §13.2); `@ket/js/ai` has the message handles. */
    trackInteraction(i: AIInteraction): void;
  };
  /** Installs a plugin now (autocapture is one); returns an uninstall function. */
  use(plugin: KetPlugin): () => void;
  /** Reports an error as a crash through `POST /i/v1/envelope` (06 §2.2); `handled` unless `props.handled` is false. */
  captureException(error: unknown, props?: Props): void;
  /** Reports a message as a crash item with `message` (06 §2.2.2). */
  captureMessage(message: string, level?: KetCrash["level"]): void;
  /** Adds a breadcrumb for the next crash. */
  addBreadcrumb(b: Omit<Breadcrumb, "ts"> & { ts?: number }): void;
  /** Feedback: `send` a `ket.feedback` item through `POST /i/v1/envelope`, read the widget `config`, `open` the widget. */
  readonly feedback: KetFeedback;
  /** In-app surveys: `check` which survey the user may see, `show` it (06 §3.5). */
  readonly surveys: KetSurveys;
  /** In-app messages (05 §11.6): triggers, Ket's renderer (lazy chunk) and the inbox. */
  readonly messages: KetMessagesClient;
  /** Custom UIs of the UI Kit (19 §7). */
  readonly ui: KetUi;
  /** The crash report dialog (06 §3.1): the widget in crash mode, linked to `crashId` (default the last crash). */
  showReportDialog(o?: ReportDialogOptions): Promise<void>;
}

export interface ComputedOptions {
  /** Read the current app user's value instead of the global one (a pk needs the user token). */
  user?: boolean;
}

export interface KetComputed {
  /** The value, or null when the key has none (or this key may not read it). */
  get<T = unknown>(key: string, opts?: ComputedOptions): Promise<T | null>;
  /** Current values first, then every change; returns unsubscribe (02 §11.3). */
  subscribe<T = unknown>(
    keys: string[],
    cb: (key: string, value: T | null, version: number) => void,
    opts?: ComputedOptions,
  ): () => void;
}

/** 02 §14.3. The 04 §13.2 signal names (`thumbs`, `edit`, `stop`, ...) are accepted as they are. */
export type AIInteractionType =
  | "view"
  | "copy"
  | "regenerate"
  | "edit_prompt"
  | "thumbs_up"
  | "thumbs_down"
  | "abandon"
  | "dwell"
  | "follow_up"
  | "share";

export interface AIInteraction {
  conversationId: string;
  messageId?: string;
  type: AIInteractionType | (string & {});
  dwellMs?: number;
  charsCopied?: number;
  value?: string | number;
  comment?: string;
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
  /** Called with every event the client accepted (after `beforeSend`). */
  onEvent(cb: (e: KetEvent) => void): () => void;
  /** Current time for events; same clock as the queue. */
  now(): number;
  /** What the crash and computed chunks read from the core. */
  state(): PluginState;
  log(...a: unknown[]): void;
}

export interface PluginState {
  host: string;
  key: string;
  consent: "granted" | "pending" | "denied";
  /** The consent bitmask events carry (SDK_SPEC §2). */
  consentBits: number;
  anonymousId: string;
  appUserId: string | null;
  /** The canonical session uuid. */
  sessionId: string;
  userToken?: string;
  /** `{key: variant}` of the flags read (05 §7.1). */
  activeFlags: Record<string, string>;
}

// biome-ignore lint/suspicious/noConfusingVoidType: a plugin may return nothing
export type KetPlugin = (api: KetPluginApi) => void | (() => void);
