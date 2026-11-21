import {
  type EvaluationDetails,
  type FlagValue,
  init,
  type Ket,
  type KetFlagsClient,
  type KetOptions,
  type Props,
} from "@ket/js";
import {
  Component,
  createContext,
  type ErrorInfo,
  type ReactNode,
  useContext,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";

export type { EvaluationDetails, FlagValue, Ket, KetOptions } from "@ket/js";

const KetContext = createContext<Ket | null>(null);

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
  const flags: KetFlagsClient = {
    ready: async () => {},
    isEnabled: (k, d = false) => (det(k) ? !!det(k)?.value : d),
    getValue: (k, d) => (det(k)?.value as typeof d) ?? d,
    getDetails: (k, d) =>
      (det(k) as EvaluationDetails<typeof d>) ?? { key: k, value: d, reason: "ERROR" },
    peek: (k, d) => (det(k)?.value as typeof d) ?? d,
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
  return <KetContext.Provider value={ket}>{children}</KetContext.Provider>;
}

/** The client; throws outside a `<KetProvider>`. */
export function useKet(): Ket {
  const ket = useContext(KetContext);
  if (!ket) throw new Error("useKet must be used inside <KetProvider>");
  return ket;
}

/**
 * The flag's value, kept current as flags change. Reads are exposures: the exposure is logged
 * after the render commits, once per (unit, flag, variant) per hour.
 */
function useValue<T extends FlagValue>(key: string, defaultValue: T): T {
  const ket = useKet();
  // The default is captured once: an inline object would otherwise change on every render.
  const def = useRef(defaultValue).current;
  const get = () => ket.flags.peek(key, def);
  const value = useSyncExternalStore((cb) => ket.flags.onChange(key, cb), get, get);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `value` re-logs the exposure when the variant changes
  useEffect(() => void ket.flags.getValue(key, def), [ket, key, def, value]);
  return value;
}

export function useFlag(key: string, defaultValue?: boolean): boolean;
export function useFlag<T extends FlagValue>(key: string, defaultValue: T): T;
export function useFlag(key: string, defaultValue: FlagValue = false): FlagValue {
  return useValue(key, defaultValue);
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
  const value = useValue<FlagValue>(flag, null);
  const current = useSyncExternalStore(
    (cb) => ket.flags.onChange(flag, cb),
    () => ket.flags.getAll()[flag]?.variant ?? null,
    () => ket.flags.getAll()[flag]?.variant ?? null,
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
