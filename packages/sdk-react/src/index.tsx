import {
  type EvaluationDetails,
  type FlagValue,
  init,
  type Ket,
  type KetFlagsClient,
  type KetOptions,
  type Props,
} from "@ket/js";
import { type AIMessage, type AIMessageIds, message } from "@ket/js/ai";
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

export type { EvaluationDetails, FlagValue, Ket, KetOptions } from "@ket/js";
export type { AIMessageIds } from "@ket/js/ai";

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
    register: noop,
    unregister: noop,
    reset: noop,
    optIn: noop,
    optOut: noop,
    hasOptedOut: () => false,
    flush: async () => {},
    shutdown: async () => {},
    debug: noop,
    setUserToken: noop,
    anonymousId: o?.bootstrap?.anonymousId ?? "",
    appUserId: o?.bootstrap?.appUserId ?? null,
    sessionId: "",
    flags,
    ai: { headers: () => ({}) },
    use: () => noop,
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

export interface KetFeatureProps {
  /** The flag key. */
  flag: string;
  /** Render only for this variant; otherwise for any truthy value. */
  variant?: string;
  fallback?: ReactNode;
  children?: ReactNode;
}

/** Renders its children when the flag is on (or on the given variant), else the fallback. */
export function KetFeature({ flag, variant, fallback = null, children }: KetFeatureProps) {
  const ket = useKet();
  const boot = useContext(BootContext) ?? ket.flags;
  const value = useValue<FlagValue>(flag, null);
  const subscribe = useCallback((cb: () => void) => ket.flags.onChange(flag, cb), [ket, flag]);
  // shortcut: getAll is O(flags) per render; fine below thousands of client-visible flags.
  const current = useSyncExternalStore(
    subscribe,
    () => ket.flags.getAll()[flag]?.variant ?? null,
    () => boot.getAll()[flag]?.variant ?? null,
  );
  const on = variant === undefined ? !!value : current === variant;
  return <>{on ? children : fallback}</>;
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

/**
 * Catches render errors below it. When the SDK has `captureException` (the crash plan adds it)
 * the error is reported through it.
 */
export class KetErrorBoundary extends Component<KetErrorBoundaryProps, BoundaryState> {
  static contextType = KetContext;
  declare context: Ket | null;
  state: BoundaryState = { failed: false, error: null };

  static getDerivedStateFromError(error: unknown): BoundaryState {
    return { failed: true, error };
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    this.context?.captureException?.(error, {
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
