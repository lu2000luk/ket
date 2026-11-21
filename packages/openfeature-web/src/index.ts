// OpenFeature web provider for Ket (05 §19 "OpenFeature providers"): wraps the `@ket/js` browser
// client. OpenFeature's static-context paradigm matches it: values are evaluated remotely for one
// user and read synchronously. `onContextChange` makes the context's user the client's identity
// (`identify`, or `reset` when it drops the targeting key) and re-evaluates; the client's flag
// changes become ConfigurationChanged events; `track` is a Ket event.
import type { EvaluationDetails, FlagValue, Ket } from "@ket/js";
import {
  type EvaluationContext,
  type FlagMetadata,
  FlagNotFoundError,
  GeneralError,
  type JsonValue,
  OpenFeatureEventEmitter,
  type Provider,
  ProviderEvents,
  ProviderNotReadyError,
  type ResolutionDetails,
  type TrackingEventDetails,
  TypeMismatchError,
} from "@openfeature/web-sdk";

const META = ["reasonDetail", "ruleId", "flagVersion", "flagId", "experimentId"] as const;
type Props = Record<string, unknown>;

/** The context's attributes other than the ids, as person properties for `identify`. */
const propsOf = (c: EvaluationContext): Props | undefined => {
  const out: Props = {};
  for (const [k, v] of Object.entries(c))
    if (k !== "targetingKey" && v !== undefined) out[k] = v instanceof Date ? v.toISOString() : v;
  return Object.keys(out).length ? out : undefined;
};

export interface KetWebProviderOptions {
  /** Send the context's other attributes as person properties on `identify`. Default false. */
  setPersonProperties?: boolean;
}

export class KetWebProvider implements Provider {
  readonly metadata = { name: "ket" } as const;
  readonly runsOn = "client" as const;
  readonly events = new OpenFeatureEventEmitter();
  private off?: () => void;

  private readonly ket: Ket;
  private readonly o: KetWebProviderOptions;

  constructor(ket: Ket, o: KetWebProviderOptions = {}) {
    this.ket = ket;
    this.o = o;
  }

  /** Makes the context's user the client's (identify / reset), then re-evaluates. */
  private async sync(c: EvaluationContext = {}): Promise<void> {
    const id = typeof c.targetingKey === "string" && c.targetingKey ? c.targetingKey : null;
    if (id && id !== this.ket.appUserId)
      this.ket.identify(id, this.o.setPersonProperties ? propsOf(c) : undefined);
    else if (!id && this.ket.appUserId) this.ket.reset();
    else return;
    await this.ket.flags.refresh();
  }

  async initialize(context?: EvaluationContext): Promise<void> {
    this.off ??= this.ket.flags.onChange("*", (d) =>
      this.events.emit(ProviderEvents.ConfigurationChanged, { flagsChanged: [d.key] }),
    );
    await this.sync(context);
    await this.ket.flags.ready();
  }

  /** The SDK shows RECONCILING (stale values stay readable) until this resolves. */
  onContextChange(_old: EvaluationContext, next: EvaluationContext): Promise<void> {
    return this.sync(next);
  }

  async onClose(): Promise<void> {
    this.off?.();
    this.off = undefined;
  }

  private resolve<T>(key: string, def: T, check: (v: unknown) => boolean): ResolutionDetails<T> {
    const d: EvaluationDetails<FlagValue> = this.ket.flags.getDetails(key, def as FlagValue);
    if (d.reason === "ERROR") {
      const msg = `${key}: ${d.errorCode ?? "ERROR"}`;
      if (d.errorCode === "FLAG_NOT_FOUND") throw new FlagNotFoundError(msg);
      if (d.errorCode === "TYPE_MISMATCH") throw new TypeMismatchError(msg);
      if (d.errorCode === "NOT_READY") throw new ProviderNotReadyError(msg);
      throw new GeneralError(msg);
    }
    if (!check(d.value)) throw new TypeMismatchError(`${key}: TYPE_MISMATCH`);
    const flagMetadata: FlagMetadata = {};
    for (const m of META) if (d[m] !== undefined) flagMetadata[m] = d[m] as string | number;
    return {
      value: d.value as T,
      reason: d.reason,
      ...(d.variant !== undefined ? { variant: d.variant } : {}),
      flagMetadata,
    };
  }

  resolveBooleanEvaluation(key: string, def: boolean) {
    return this.resolve(key, def, (v) => typeof v === "boolean");
  }
  resolveStringEvaluation(key: string, def: string) {
    return this.resolve(key, def, (v) => typeof v === "string");
  }
  resolveNumberEvaluation(key: string, def: number) {
    return this.resolve(key, def, (v) => typeof v === "number");
  }
  resolveObjectEvaluation<T extends JsonValue>(key: string, def: T) {
    return this.resolve(key, def, (v) => v !== null && typeof v === "object");
  }

  track(name: string, _context: EvaluationContext, details: TrackingEventDetails): void {
    this.ket.track(name, { ...details });
  }
}
