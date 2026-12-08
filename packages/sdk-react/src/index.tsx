import {
  type ComputedOptions,
  type EvaluationDetails,
  type FlagValue,
  type InAppMessage,
  init,
  type Ket,
  type KetFlagsClient,
  type KetOptions,
  type Props,
  type UiDescriptor,
  type UiHandle,
  type UiShowOptions,
} from "@ket/js";
import {
  type AIMessage,
  type AIMessageIds,
  type AIPrediction,
  DEFAULT_SENTIMENT_OPTIONS,
  message,
  nearestOption,
  type SentimentOption,
} from "@ket/js/ai";
import {
  FeedbackButton as UiFeedbackButton,
  type FeedbackButtonProps as UiFeedbackButtonProps,
} from "@ket/ui/feedback/react";
import {
  Component,
  createContext,
  type ErrorInfo,
  type HTMLAttributes,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";

export type {
  ComputedOptions,
  EvaluationDetails,
  FeedbackInput,
  FeedbackOpenOptions,
  FeedbackResult,
  FeedbackWidgetOptions,
  FlagValue,
  InAppMessage,
  Ket,
  KetMessagesClient,
  KetOptions,
  ReportDialogOptions,
  UiDescriptor,
  UiHandle,
  UiShowOptions,
  WidgetLook,
} from "@ket/js";
export type { AIMessageIds, AIPrediction, SentimentOption } from "@ket/js/ai";

const KetContext = createContext<Ket | null>(null);
/** What the server rendered from: `bootstrap.flags` only. Hydration reads it, so markup matches. */
const BootContext = createContext<KetFlagsClient | null>(null);

type Details = EvaluationDetails<FlagValue>;
const noop = () => {};
const isDetails = (v: unknown): v is Details =>
  typeof v === "object" && v !== null && "value" in v && typeof (v as Details).reason === "string";

/** A server render: nothing is sent or stored, and flags read from the bootstrap payload. */
function serverKet(o?: KetOptions): Ket {
  const boot = o?.bootstrap?.flags ?? {};
  const det = (key: string): Details | undefined => {
    const v = boot[key];
    if (v === undefined) return undefined;
    return isDetails(v) ? v : { key, value: v as FlagValue, reason: "STATIC" };
  };
  // The same rules as the browser client's reads (@ket/js flags.ts), so both render alike.
  const fits = (k: string, v: FlagValue, d: FlagValue, kind?: Kind) => {
    if (kind === "int") return Number.isSafeInteger(v);
    if (kind === "config")
      return typeof v === "object" && v !== null && Array.isArray(v) === Array.isArray(d);
    if (kind !== "enum") return d === null || v === null || typeof v === typeof d;
    const b = boot[k];
    const m = isDetails(b)
      ? ((b as { enum?: unknown }).enum ?? (b as { members?: unknown }).members)
      : 0;
    return typeof v === "string" && (!Array.isArray(m) || (m.includes(v) && m.includes(d)));
  };
  const details = <T extends FlagValue>(k: string, d: T, kind?: Kind): EvaluationDetails<T> => {
    const f = det(k);
    if (!f) return { key: k, value: d, reason: "ERROR", errorCode: "FLAG_NOT_FOUND" };
    if (f.reason === "ERROR") return { ...f, value: d };
    if (!fits(k, f.value, d, kind))
      return { key: k, value: d, reason: "ERROR", errorCode: "TYPE_MISMATCH" };
    return f as EvaluationDetails<T>;
  };
  const flags: KetFlagsClient = {
    ready: async () => {},
    isEnabled: (k, d = false) => !!details(k, d).value,
    getValue: (k, d) => details(k, d).value,
    getDetails: (k, d) => details(k, d),
    getInt: (k, d) => details(k, d, "int").value,
    getEnum: (k, d) => details(k, d, "enum").value,
    getConfig: <T extends object>(k: string, d: T) =>
      details(k, d as unknown as FlagValue, "config").value as unknown as T,
    peek: (k, d, kind) => details(k, d, kind).value,
    peekDetails: (k, d) => details(k, d),
    getAll: () => Object.fromEntries(Object.keys(boot).map((k) => [k, det(k) as Details])),
    onChange: () => noop,
    setOverrides: noop,
    refresh: async () => {},
  };
  return {
    track: noop,
    identify: noop,
    alias: noop,
    group: noop,
    page: noop,
    setUserProperties: noop,
    setOnce: noop,
    unset: noop,
    register: noop,
    registerOnce: noop,
    unregister: noop,
    superProperties: {},
    groups: {},
    resetGroups: noop,
    reset: noop,
    optIn: noop,
    optOut: noop,
    hasOptedOut: () => false,
    hasOptedIn: () => false,
    consent: {
      get: () => ({
        analytics: "pending",
        marketing: "pending",
        personalization: "pending",
        replay: "pending",
        ai_logging: "pending",
      }),
      set: noop,
      grantAll: noop,
      denyAll: noop,
      onChange: () => noop,
      showSettings: noop,
      region: null,
      mode: null,
      ready: new Promise<void>(() => {}),
      needsPrompt: false,
      banner: null,
      decidedAt: null,
    },
    ui: {
      ready: async () => {},
      descriptor: () => null,
      prefetch: async () => {},
      eligible: noop,
      intent: () => noop,
      show: async (_slot, op) => {
        await op?.fallback?.();
        return { custom: false, update: noop, close: async () => {} };
      },
      load: async () => undefined,
      refresh: async () => {},
    },
    forgetMe: async () => {},
    flush: async () => {},
    shutdown: async () => {},
    debug: noop,
    setUserToken: noop,
    anonymousId: o?.bootstrap?.anonymousId ?? "",
    appUserId: o?.bootstrap?.appUserId ?? null,
    sessionId: "",
    sessionHeaders: () => ({}),
    flags,
    computed: { get: async () => null, subscribe: () => noop },
    ai: { headers: () => ({}), trackInteraction: noop },
    use: () => noop,
    captureException: noop,
    captureMessage: noop,
    addBreadcrumb: noop,
    feedback: {
      config: () => Promise.reject(new Error("@ket/react: no feedback on the server")),
      send: () => Promise.reject(new Error("@ket/react: no feedback on the server")),
      open: async () => {},
      close: noop,
    },
    surveys: { check: async () => null, show: async () => false, close: noop },
    messages: {
      onMessage: () => noop,
      show: async () => false,
      open: async () => false,
      inbox: async () => [],
      eligible: async () => [],
      refresh: async () => {},
      shown: noop,
      clicked: noop,
      dismissed: noop,
    },
    showReportDialog: async () => {},
  };
}

export interface KetProviderProps {
  /** An existing client, e.g. from `init()` in your own bootstrap code. */
  client?: Ket;
  /** Or: a public key and options; the provider calls `init()` once, in the browser. */
  apiKey?: `ket_pk_${string}`;
  /** With `client`, pass the same options too when the page is hydrated: hydration reads `bootstrap`. */
  options?: KetOptions;
  children?: ReactNode;
}

/** Makes the client available to hooks. Server renders get a stub, so it is safe in SSR. */
export function KetProvider({ client, apiKey, options, children }: KetProviderProps) {
  const [ket] = useState<Ket>(() => {
    if (client) return client;
    if (typeof window === "undefined") return serverKet(options);
    if (!apiKey || !options)
      throw new Error("<KetProvider> needs `client`, or `apiKey` and `options`");
    return init(apiKey, options);
  });
  const [boot] = useState(() => serverKet(options).flags);
  return (
    <KetContext.Provider value={ket}>
      <BootContext.Provider value={boot}>{children}</BootContext.Provider>
    </KetContext.Provider>
  );
}

/** The client; throws outside a `<KetProvider>`. */
export function useKet(): Ket {
  const ket = useContext(KetContext);
  if (!ket) throw new Error("useKet must be used inside <KetProvider>");
  return ket;
}

type Kind = "int" | "enum" | "config";

/**
 * The flag's value, kept current as flags change. Reads are exposures: logged after the render
 * commits and again whenever the flag changes, even when the new value equals the shown one (a
 * control arm that equals the default), once per (unit, flag, variant) per hour.
 */
function useValue<T extends FlagValue>(key: string, defaultValue: T, kind?: Kind): T {
  const ket = useKet();
  const boot = useContext(BootContext) ?? ket.flags;
  // The default is captured once: an inline object would otherwise change on every render.
  const def = useRef(defaultValue).current;
  const subscribe = useCallback((cb: () => void) => ket.flags.onChange(key, cb), [ket, key]);
  const value = useSyncExternalStore(
    subscribe,
    () => ket.flags.peek(key, def, kind),
    () => boot.peek(key, def, kind),
  );
  useEffect(() => {
    const f = ket.flags;
    const expose = () =>
      void (kind === "int"
        ? f.getInt(key, def as unknown as number)
        : kind === "enum"
          ? f.getEnum(key, def as unknown as string)
          : kind === "config"
            ? f.getConfig(key, def as unknown as object)
            : f.getValue(key, def));
    expose();
    return f.onChange(key, expose);
  }, [ket, key, def, kind]);
  return value;
}

export function useFlag(key: string, defaultValue?: boolean): boolean;
export function useFlag<T extends FlagValue>(key: string, defaultValue: T): T;
export function useFlag(key: string, defaultValue: FlagValue = false): FlagValue {
  return useValue(key, defaultValue);
}

/** An integer flag (R-14): a non-integer value gives the default. */
export function useFlagInt(key: string, defaultValue: number): number {
  return useValue(key, defaultValue, "int");
}

/** An enum flag (R-14): a value outside the flag's members gives the default. */
export function useFlagEnum<T extends string>(key: string, defaultValue: T): T {
  return useValue(key, defaultValue, "enum");
}

/** Remote config (05 §9, §19 `useConfig`): a json flag's object; another value gives the default. */
export function useConfig<T extends object>(key: string, defaultValue: T): T {
  return useValue(key, defaultValue as unknown as FlagValue, "config") as unknown as T;
}

/** A flag's payload: the JSON value of a config or multivariate flag. */
export function useFlagPayload<T extends FlagValue>(key: string, defaultValue: T): T {
  return useValue(key, defaultValue);
}

/**
 * Every flag's details, kept current (no exposures: use the single-flag hooks for reads that
 * should count). The first render shows the bootstrap, like the server did.
 */
export function useFlags(): Record<string, EvaluationDetails<FlagValue>> {
  const ket = useKet();
  const boot = useContext(BootContext) ?? ket.flags;
  const [all, setAll] = useState(() => boot.getAll());
  useEffect(() => {
    setAll(ket.flags.getAll());
    return ket.flags.onChange("*", () => setAll(ket.flags.getAll()));
  }, [ket]);
  return all;
}

/**
 * Per-purpose consent (06 §5.3.2): the current state, re-rendered on every decision, plus `set`,
 * `grantAll`, `denyAll`, `showSettings` and whether the banner should ask (`needsPrompt`).
 */
export function useConsent() {
  const ket = useKet();
  const [state, setState] = useState(() => ket.consent.get());
  const [ready, setReady] = useState(false);
  useEffect(() => {
    let live = true;
    setState(ket.consent.get());
    void ket.consent.ready.then(() => {
      if (!live) return;
      setReady(true);
      setState(ket.consent.get());
    });
    const off = ket.consent.onChange(setState);
    return () => {
      live = false;
      off();
    };
  }, [ket]);
  return {
    state,
    ready,
    needsPrompt: ready && ket.consent.needsPrompt,
    region: ket.consent.region,
    mode: ket.consent.mode,
    set: ket.consent.set,
    grantAll: ket.consent.grantAll,
    denyAll: ket.consent.denyAll,
    showSettings: ket.consent.showSettings,
  };
}

/**
 * False until the client has its first flag values (bootstrap, cache or Ket). The server render
 * and the first client render say true exactly when `bootstrap.flags` is set, so they agree.
 */
export function useFlagsReady(): boolean {
  const ket = useKet();
  const boot = useContext(BootContext) ?? ket.flags;
  const [ready, setReady] = useState(() => Object.keys(boot.getAll()).length > 0);
  useEffect(() => {
    let live = true;
    void ket.flags.ready().then(() => live && setReady(true));
    return () => {
      live = false;
    };
  }, [ket]);
  return ready;
}

export interface KetFeatureProps {
  /** The flag key. */
  flag: string;
  /** Render only for this variant; otherwise for any truthy value. */
  variant?: string;
  fallback?: ReactNode;
  /** Rendered until the first flag values are in; without it the fallback shows meanwhile. */
  loading?: ReactNode;
  children?: ReactNode;
}

/** Renders its children when the flag is on (or on the given variant), else the fallback. */
export function KetFeature({ flag, variant, fallback = null, loading, children }: KetFeatureProps) {
  const ket = useKet();
  const boot = useContext(BootContext) ?? ket.flags;
  const value = useValue<FlagValue>(flag, null);
  const ready = useFlagsReady();
  const subscribe = useCallback((cb: () => void) => ket.flags.onChange(flag, cb), [ket, flag]);
  // One flag's details, no exposure (useValue logs it): a primitive snapshot, O(1) per render.
  const current = useSyncExternalStore(
    subscribe,
    () => ket.flags.peekDetails(flag, null).variant ?? null,
    () => boot.peekDetails(flag, null).variant ?? null,
  );
  if (loading !== undefined && !ready) return <>{loading}</>;
  const on = variant === undefined ? !!value : current === variant;
  return <>{on ? children : fallback}</>;
}

/**
 * Identifies the signed-in user: `identify` when `appUserId` is set or changes, `reset()` when it
 * goes from a user to null (logout). `undefined` means "not known yet" and does nothing.
 */
export function useKetIdentify(
  appUserId: string | null | undefined,
  opts?: { set?: Props; setOnce?: Props; userToken?: string },
): void {
  const ket = useKet();
  const prev = useRef<string | null | undefined>(undefined);
  const { set, setOnce, userToken } = opts ?? {};
  // biome-ignore lint/correctness/useExhaustiveDependencies: identify again only when the id or token changes
  useEffect(() => {
    if (appUserId) ket.identify(appUserId, set, setOnce, userToken ? { userToken } : undefined);
    else if (appUserId === null && prev.current) ket.reset();
    prev.current = appUserId;
  }, [ket, appUserId, userToken]);
}

/** A `$pageview` each time `path` changes, for apps that route without autocapture. */
export function useKetPageview(path: string, properties?: Props): void {
  const ket = useKet();
  // biome-ignore lint/correctness/useExhaustiveDependencies: one pageview per path
  useEffect(() => ket.page(properties), [ket, path]);
}

/**
 * A computed value (02 §11), live: null on the server and until the first value arrives, then
 * every change from `/c/v1/stream` (or polling).
 */
export function useComputed<T = unknown>(key: string, opts?: ComputedOptions): T | null {
  const ket = useKet();
  const [value, setValue] = useState<T | null>(null);
  const user = !!opts?.user;
  useEffect(() => {
    setValue(null);
    return ket.computed.subscribe<T>([key], (_k, v) => setValue(() => v), { user });
  }, [ket, key, user]);
  return value;
}

/**
 * A UI Kit slot (19 §7.5): the descriptor of `slot` once the loader has it (null: the built-in UI shows), and
 * `show`/`prefetch` bound to the slot. Needs `options.ui`.
 */
export function useKetUi(slot: string) {
  const ket = useKet();
  const [descriptor, setDescriptor] = useState<UiDescriptor | null>(() => ket.ui.descriptor(slot));
  useEffect(() => {
    let live = true;
    void ket.ui.ready().then(() => live && setDescriptor(ket.ui.descriptor(slot)));
    return () => {
      live = false;
    };
  }, [ket, slot]);
  const show = useCallback((o?: UiShowOptions) => ket.ui.show(slot, o), [ket, slot]);
  const prefetch = useCallback(() => ket.ui.prefetch(slot), [ket, slot]);
  return { descriptor, show, prefetch };
}

export interface KetUiProps extends Omit<UiShowOptions, "target" | "fallback"> {
  /** `consent_banner`, `survey:srv_…`, `in_app:<key>`, … */
  slot: string;
  /** The built-in UI, rendered when no custom UI is bound or it fails. */
  fallback?: ReactNode;
  className?: string;
}

/**
 * Renders a UI Kit slot in place (19 §7.5): the custom UI mounts inside this element with its own runtime (a
 * `runtime: "react"` item brings its own React, so it never mixes with the app's); without one, `fallback` renders.
 * Changing `props` updates the mounted UI.
 */
export function KetUi({ slot, props, actions, closeOn, fallback = null, className }: KetUiProps) {
  const ket = useKet();
  const ref = useRef<HTMLDivElement>(null);
  const handle = useRef<UiHandle | null>(null);
  const [builtIn, setBuiltIn] = useState(false);
  const latest = useRef({ props, actions });
  latest.current = { props, actions };
  // biome-ignore lint/correctness/useExhaustiveDependencies: props, actions and closeOn are read per mount (props update below)
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    let live = true;
    setBuiltIn(false);
    // actions resolve at call time, so a re-render with new handlers needs no remount
    const acts = Object.fromEntries(
      Object.keys(latest.current.actions ?? {}).map((n) => [
        n,
        (...a: unknown[]) => latest.current.actions?.[n]?.(...a),
      ]),
    );
    void ket.ui
      .show(slot, {
        target: el,
        props: latest.current.props,
        actions: acts,
        closeOn,
        fallback: () => live && setBuiltIn(true),
      })
      .then((h) => {
        if (live) handle.current = h;
        else void h.close();
      });
    return () => {
      live = false;
      void handle.current?.close();
      handle.current = null;
    };
  }, [ket, slot]);
  useEffect(() => {
    if (props) handle.current?.update(props);
  }, [props]);
  return (
    <div ref={ref} className={className} data-ket-slot={slot}>
      {builtIn ? fallback : null}
    </div>
  );
}

/**
 * React 19 root options (`createRoot(el, ketRootErrorHandlers(ket))`): uncaught render errors are
 * reported as unhandled crashes, errors an error boundary caught as handled ones. A boundary that
 * is a `<KetErrorBoundary>` reports too; the crash client drops the repeat (same error within 5 s).
 */
export function ketRootErrorHandlers(ket: Ket) {
  const report = (handled: boolean) => (error: unknown, info: { componentStack?: string | null }) =>
    ket.captureException(error, { handled, $component_stack: info.componentStack ?? "" });
  return { onUncaughtError: report(false), onCaughtError: report(true) };
}

export interface KetErrorBoundaryProps {
  /** Rendered after an error; a function gets the error and a `reset` that retries the children. */
  fallback?: ReactNode | ((error: unknown, reset: () => void) => ReactNode);
  onError?: (error: unknown, info: ErrorInfo) => void;
  children?: ReactNode;
}

interface BoundaryState {
  failed: boolean;
  error: unknown;
}

/** Catches render errors below it and reports them through `ket.captureException` (handled). */
export class KetErrorBoundary extends Component<KetErrorBoundaryProps, BoundaryState> {
  static contextType = KetContext;
  declare context: Ket | null;
  state: BoundaryState = { failed: false, error: null };

  static getDerivedStateFromError(error: unknown): BoundaryState {
    return { failed: true, error };
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    this.context?.captureException(error, {
      $component_stack: info.componentStack ?? "",
    } as Props);
    this.props.onError?.(error, info);
  }

  reset = () => this.setState({ failed: false, error: null });

  render() {
    if (!this.state.failed) return this.props.children;
    const { fallback = null } = this.props;
    return typeof fallback === "function" ? fallback(this.state.error, this.reset) : fallback;
  }
}

export interface UseAIMessage
  extends Pick<AIMessage, "thumbs" | "rate" | "regenerated" | "edited" | "stopped"> {
  /** Attach to the message element: copy, dwell (visibility) and abandon (unmount) capture. */
  ref: (el: Element | null) => void;
}

/** `$ai_interaction` signals for one assistant message (04 §13.2). */
export function useAIMessage({ messageId, conversationId }: AIMessageIds): UseAIMessage {
  const ket = useKet();
  const m = useMemo(
    () => message(ket, { messageId, conversationId }),
    [ket, messageId, conversationId],
  );
  const [el, ref] = useState<Element | null>(null);
  useEffect(() => (el ? m.observe(el) : undefined), [m, el]);
  const { thumbs, rate, regenerated, edited, stopped } = m;
  return { ref, thumbs, rate, regenerated, edited, stopped };
}

export interface KetAIMessageProps extends AIMessageIds, HTMLAttributes<HTMLDivElement> {}

/** A `<div>` around an assistant message: copy, dwell and abandon capture (04 §13.2). */
export function KetAIMessage({ messageId, conversationId, ...rest }: KetAIMessageProps) {
  const { ref } = useAIMessage({ messageId, conversationId });
  return <div ref={ref} {...rest} />;
}

export interface AIFeedbackProps extends AIMessageIds {
  /** The server estimate (`ai_satisfaction.get_estimates`, read by the app backend with its secret key). */
  prediction?: AIPrediction | null;
  /** The configured sentiment options (06 §3.6); a subset or reorder of them is fine. Default: the built-in set. */
  options?: readonly SentimentOption[];
  /** Pre-select only at or above this confidence (default 0.7). */
  minConfidence?: number;
  /** The question; it gets the pre-selected option (if any). */
  question?: (predicted: SentimentOption | undefined) => string;
  /** Shown once the user answered (default "Thanks for the feedback."). */
  thanks?: ReactNode;
  /** After the `sentiment` signal was sent. */
  onSubmit?: (option: SentimentOption) => void;
  className?: string;
}

const ICONS: Record<string, string> = { "thumbs-up": "👍", "thumbs-down": "👎" };

const defaultQuestion = (p: SentimentOption | undefined) =>
  p && p.score < 0.5 ? "Was this not helpful?" : "Was this helpful?";

/**
 * Feedback buttons for one assistant message (04 §13.2), pre-selected from the server's estimate: the option nearest
 * the prediction is marked (`data-predicted`) and the copy is a question, never a recorded answer. Nothing is sent
 * until the user picks an option, which sends one `sentiment` signal with its `value`.
 */
export function AIFeedback({
  messageId,
  conversationId,
  prediction,
  options = DEFAULT_SENTIMENT_OPTIONS,
  minConfidence = 0.7,
  question = defaultQuestion,
  thanks = "Thanks for the feedback.",
  onSubmit,
  className,
}: AIFeedbackProps) {
  const ket = useKet();
  const m = useMemo(
    () => message(ket, { messageId, conversationId }),
    [ket, messageId, conversationId],
  );
  const [chosen, setChosen] = useState<string | null>(null);
  const confident = (prediction?.confidence ?? 0) >= minConfidence;
  const predicted = confident ? nearestOption(options, prediction) : undefined;
  const q = question(predicted);
  const pick = (o: SentimentOption) => {
    if (chosen !== null) return;
    setChosen(o.value);
    m.sentiment(o.value);
    onSubmit?.(o);
  };
  return (
    <fieldset aria-label={q} className={className} data-ket-ai-feedback="">
      <legend>{q}</legend>
      {options.map((o) => (
        <button
          key={o.value}
          type="button"
          aria-pressed={chosen === o.value}
          disabled={chosen !== null && chosen !== o.value}
          data-predicted={chosen === null && predicted?.value === o.value ? "true" : undefined}
          onClick={() => pick(o)}
        >
          {o.icon ? `${ICONS[o.icon] ?? o.icon} ` : ""}
          {o.label}
        </button>
      ))}
      {chosen !== null && <output>{thanks}</output>}
    </fieldset>
  );
}

export type UseFeedback = Ket["feedback"] & Pick<Ket, "showReportDialog">;

/**
 * Feedback (06 §3.1): `send` and `config`, `open`/`close` of the client's widget and the crash report dialog
 * (`showReportDialog({crashId})`, default the last crash). The widget is a lazy chunk.
 */
export function useFeedback(): UseFeedback {
  const ket = useKet();
  return useMemo<UseFeedback>(
    () => ({
      send: (f) => ket.feedback.send(f),
      config: () => ket.feedback.config(),
      open: (o) => ket.feedback.open(o),
      close: () => ket.feedback.close(),
      showReportDialog: (o) => ket.showReportDialog(o),
    }),
    [ket],
  );
}

export interface FeedbackButtonProps extends Omit<UiFeedbackButtonProps, "client"> {
  /** Default: the provider's client. */
  client?: UiFeedbackButtonProps["client"];
}

/**
 * A button that opens the feedback widget (`@ket/ui`), sending through the provider's client. Each button has its
 * own widget, removed on unmount; `options` and `openWith` set its locale, subsets, theme, links or crash mode.
 */
export function FeedbackButton({ client, ...rest }: FeedbackButtonProps) {
  const ket = useKet();
  return <UiFeedbackButton client={client ?? ket.feedback} {...rest} />;
}

/** What `<KetInAppHost render>` gets to report on a message it draws itself. */
export interface InAppActions {
  /** A button (index) was used; `close` defaults to true. */
  click(button?: number, close?: boolean): void;
  /** The user dismissed it. */
  dismiss(): void;
}

export interface KetInAppHostProps {
  /**
   * Draw a message yourself: return a node (rendered in place of Ket's renderer), or null/undefined to let Ket render
   * it. Kind "custom" is only ever shown through this.
   */
  render?: (m: InAppMessage, actions: InAppActions) => ReactNode | null | undefined;
}

/**
 * Shows the client's in-app messages (05 §11.6) as their triggers fire: Ket's renderer (a lazy Shadow DOM chunk)
 * draws the built-in kinds and surveys; `render` draws any message yourself, reported as `$message_*` events.
 * Mount it once, inside `<KetProvider>`.
 */
export function KetInAppHost({ render }: KetInAppHostProps) {
  const ket = useKet();
  const renderRef = useRef(render);
  renderRef.current = render;
  const [own, setOwn] = useState<{ m: InAppMessage; node: ReactNode } | null>(null);

  useEffect(
    () =>
      ket.messages.onMessage((m) => {
        const r = renderRef.current;
        if (!r) return m.kind === "custom" ? false : undefined;
        const close = () => setOwn((o) => (o?.m.id === m.id ? null : o));
        const node = r(m, {
          click(button, shut = true) {
            ket.messages.clicked(m.id, button);
            if (shut) close();
          },
          dismiss() {
            ket.messages.dismissed(m.id);
            close();
          },
        });
        if (node === null || node === undefined) return m.kind === "custom" ? false : undefined;
        setOwn({ m, node });
        return false;
      }),
    [ket],
  );

  const shownId = own?.m.id;
  useEffect(() => {
    if (shownId) ket.messages.shown(shownId);
  }, [ket, shownId]);

  return own ? own.node : null;
}

export interface UseInbox {
  messages: InAppMessage[];
  loading: boolean;
  error: unknown;
  refresh(): Promise<void>;
  /** Shows an entry with Ket's renderer. */
  open(m: InAppMessage): Promise<boolean>;
  /** Removes an entry (a `$message_dismissed`; Ket drops it from the inbox). */
  dismiss(m: InAppMessage): void;
}

/** The user's in-app inbox (05 §11.6, the `$inbox` list journeys fill), loaded on mount and when the user changes. */
export function useInbox(): UseInbox {
  const ket = useKet();
  const [messages, setMessages] = useState<InAppMessage[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<unknown>(null);
  const user = ket.appUserId;

  const refresh = useCallback(async () => {
    setLoading(true);
    try {
      setMessages(await ket.messages.inbox());
      setError(null);
    } catch (e) {
      setError(e);
    } finally {
      setLoading(false);
    }
  }, [ket]);

  // biome-ignore lint/correctness/useExhaustiveDependencies: reload when the identified user changes
  useEffect(() => {
    if (typeof window !== "undefined") void refresh();
  }, [refresh, user]);

  return useMemo(
    () => ({
      messages,
      loading,
      error,
      refresh,
      open: (m: InAppMessage) => ket.messages.open(m),
      dismiss(m: InAppMessage) {
        ket.messages.dismissed(m.id);
        setMessages((l) => l.filter((x) => x.id !== m.id));
      },
    }),
    [ket, messages, loading, error, refresh],
  );
}
