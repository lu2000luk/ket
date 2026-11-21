// OpenFeature server provider for Ket (05 §19 "OpenFeature providers"): resolves through the server
// client's local evaluation (`ket.flags.evaluateAsync`, so server-locality flags work too), with
// Ket's typed checks (integer and enum flags, R-14), reasons passed through (they are OpenFeature's,
// 05 §4.4), Ket error codes mapped to OpenFeature errors, rule changes as ConfigurationChanged
// events, and `track` as a Ket event.
import {
  type EvaluationContext,
  type EvaluationContextValue,
  type FlagMetadata,
  FlagNotFoundError,
  GeneralError,
  type JsonValue,
  OpenFeatureEventEmitter,
  ParseError,
  type Provider,
  ProviderEvents,
  ProviderNotReadyError,
  type ResolutionDetails,
  type TrackingEventDetails,
  TypeMismatchError,
} from "@openfeature/server-sdk";

/** What the provider needs of a `@ket/js/node` or `@ket/js/edge` client. */
export interface KetServerLike {
  flags: {
    ready(): Promise<void>;
    evaluate(ctx: KetContext, key: string, def: unknown): { reason: string; errorCode?: string };
    evaluateAsync(
      ctx: KetContext,
      key: string,
      def: unknown,
      kind?: "boolean" | "string" | "number" | "integer" | "enum" | "json",
    ): Promise<KetDetails>;
    info(key: string): { type: string; enum?: string[] } | undefined;
    onChange(cb: (keys: string[]) => void): () => void;
  };
  capture(e: {
    event: string;
    userId?: string;
    anonymousId?: string;
    properties?: Record<string, unknown>;
  }): void;
}

interface KetDetails {
  value: unknown;
  variant?: string;
  reason: string;
  reasonDetail?: string;
  ruleId?: string;
  flagVersion?: number;
  errorCode?: string;
  flagId?: string;
  experimentId?: string;
}

/** The Ket evaluation context (05 §19). */
export interface KetContext {
  user?: { appId?: string; anonymousId?: string; props?: Record<string, unknown> };
  group?: Record<string, { id: string; props?: Record<string, unknown> }>;
  device?: Record<string, unknown>;
  app?: { version?: string; build?: string };
  ctx?: Record<string, unknown>;
  stickyAssignments?: Record<string, string>;
}

const PASS = ["group", "device", "app", "ctx", "stickyAssignments"] as const;
const isObj = (v: unknown): v is Record<string, unknown> =>
  v !== null && typeof v === "object" && !Array.isArray(v) && !(v instanceof Date);
const plain = (v: EvaluationContextValue): unknown =>
  v instanceof Date
    ? v.toISOString()
    : Array.isArray(v)
      ? v.map(plain)
      : isObj(v)
        ? Object.fromEntries(
            Object.entries(v).map(([k, x]) => [k, plain(x as EvaluationContextValue)]),
          )
        : v;

/**
 * OpenFeature context → Ket context: `targetingKey` is the app user id, `anonymousId` the anonymous
 * id; `group`, `device`, `app`, `ctx` and `stickyAssignments` pass through when they are objects;
 * every other attribute is a user property (dates as ISO strings).
 */
export function toKetContext(c: EvaluationContext = {}): KetContext {
  const out: Record<string, unknown> = {};
  const props: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(c)) {
    if (k === "targetingKey" || k === "anonymousId" || v === undefined) continue;
    if ((PASS as readonly string[]).includes(k) && isObj(v)) out[k] = plain(v);
    else props[k] = plain(v as EvaluationContextValue);
  }
  const user = {
    ...(typeof c.targetingKey === "string" && c.targetingKey ? { appId: c.targetingKey } : {}),
    ...(typeof c.anonymousId === "string" && c.anonymousId ? { anonymousId: c.anonymousId } : {}),
    ...(Object.keys(props).length ? { props } : {}),
  };
  return { ...out, ...(Object.keys(user).length ? { user } : {}) } as KetContext;
}

const META = ["reasonDetail", "ruleId", "flagVersion", "flagId", "experimentId"] as const;

/** Ket error codes (packages/flag-vectors) → OpenFeature errors. */
function fail(key: string, code: string | undefined): never {
  const msg = `${key}: ${code ?? "ERROR"}`;
  switch (code) {
    case "FLAG_NOT_FOUND":
      throw new FlagNotFoundError(msg);
    case "TYPE_MISMATCH":
      throw new TypeMismatchError(msg);
    case "NOT_READY":
      throw new ProviderNotReadyError(msg);
    case "PARSE_ERROR":
      throw new ParseError(msg);
    default:
      // NEEDS_REMOTE, REMOTE_TIMEOUT, REMOTE_ERROR and anything newer
      throw new GeneralError(msg);
  }
}

export class KetProvider implements Provider {
  readonly metadata = { name: "ket" } as const;
  readonly runsOn = "server" as const;
  readonly events = new OpenFeatureEventEmitter();
  private off?: () => void;
  private ready = false;

  private readonly ket: KetServerLike;

  constructor(ket: KetServerLike) {
    this.ket = ket;
  }

  async initialize(): Promise<void> {
    this.off ??= this.ket.flags.onChange((keys) => {
      if (this.ready) this.events.emit(ProviderEvents.ConfigurationChanged, { flagsChanged: keys });
      else {
        this.ready = true;
        this.events.emit(ProviderEvents.Ready);
      }
    });
    await this.ket.flags.ready();
    // ready() also resolves on its init timeout: a probe read says whether rules are in. It has no
    // side effects (a missing flag logs no exposure and no eval count).
    const probe = this.ket.flags.evaluate({}, "\u0000ket-ready-probe", null);
    if (probe.errorCode === "NOT_READY")
      throw new ProviderNotReadyError("no Ket flag rules yet (still waiting for them)");
    this.ready = true;
  }

  async onClose(): Promise<void> {
    this.off?.();
    this.off = undefined;
  }

  private async resolve<T>(
    key: string,
    def: T,
    context: EvaluationContext,
    kind: "boolean" | "string" | "number" | "object",
  ): Promise<ResolutionDetails<T>> {
    const info = this.ket.flags.info(key);
    const k =
      kind === "number"
        ? info?.type === "integer"
          ? "integer"
          : "number"
        : kind === "string"
          ? info?.type === "enum"
            ? "enum"
            : "string"
          : kind === "object"
            ? "json"
            : "boolean";
    const d = await this.ket.flags.evaluateAsync(toKetContext(context), key, def, k);
    if (d.reason === "ERROR") fail(key, d.errorCode);
    if (kind === "object" && (d.value === null || typeof d.value !== "object"))
      fail(key, "TYPE_MISMATCH");
    const flagMetadata: FlagMetadata = {};
    for (const m of META) if (d[m] !== undefined) flagMetadata[m] = d[m] as string | number;
    if (info?.enum) flagMetadata.enum = info.enum.join(",");
    return {
      value: d.value as T,
      reason: d.reason,
      ...(d.variant !== undefined ? { variant: d.variant } : {}),
      flagMetadata,
    };
  }

  resolveBooleanEvaluation(key: string, def: boolean, ctx: EvaluationContext) {
    return this.resolve(key, def, ctx, "boolean");
  }
  /** An enum flag is checked against its members (and the default must be one, R-14). */
  resolveStringEvaluation(key: string, def: string, ctx: EvaluationContext) {
    return this.resolve(key, def, ctx, "string");
  }
  /** An integer flag gives whole numbers only (else TYPE_MISMATCH). */
  resolveNumberEvaluation(key: string, def: number, ctx: EvaluationContext) {
    return this.resolve(key, def, ctx, "number");
  }
  resolveObjectEvaluation<T extends JsonValue>(key: string, def: T, ctx: EvaluationContext) {
    return this.resolve(key, def, ctx, "object");
  }

  /** `client.track(name, context, details)` → a Ket event for the context's user. */
  track(name: string, context: EvaluationContext, details: TrackingEventDetails): void {
    const c = toKetContext(context);
    this.ket.capture({
      event: name,
      userId: c.user?.appId,
      anonymousId: c.user?.anonymousId,
      properties: { ...details },
    });
  }
}
