// Fixture shaped like docs/plan/03 §15 (@ket/script-types): callable registries, literal-union overlay,
// readonly context, hook handlers with a `.background` variant. Only what the generator must cope with.

/** Epoch milliseconds. */
export type EpochMs = number;

/** Model aliases of the project; the generated per-project overlay narrows this to literal unions. */
export type ModelAlias = "default" | "cheaper" | (string & {});

export type ProviderKind = "openrouter" | "anthropic" | "gemini" | "openai_compatible";

export interface ModelRef {
  readonly alias: ModelAlias | null;
  /** `mdl_...` or `raw:<provider>/<model>`. */
  readonly id: string;
  readonly provider: ProviderKind;
  readonly contextWindow: number;
}

/** Callable: `ctx.models("cheaper")`. Returns the same object for the same alias within an invocation. */
export interface ModelRegistry {
  /** @throws KetError("unknown_model") */
  (alias: ModelAlias): ModelRef;
  list(): ModelRef[];
  has(alias: string): boolean;
}

export interface HookCtx {
  readonly models: ModelRegistry;
  readonly user: { readonly id: string; readonly lastSeenAt: EpochMs } | null;
  /** Keep work running after the handler returns (bounded by the async budget). */
  waitUntil(p: Promise<unknown>): void;
}

/**
 * Registers a hook handler.
 *
 * @example
 * ```ts
 * export default hooks.onRequest(async (ctx) => ctx.models("cheaper"));
 * ```
 */
export declare const hooks: {
  onRequest(handler: (ctx: HookCtx) => ModelRef | undefined | Promise<ModelRef | undefined>): void;
  /** `.background` variant: runs after the response, never blocks it (R-5). */
  onRequestBackground(handler: (ctx: HookCtx) => Promise<undefined> | undefined): void;
};

export declare class KetError extends Error {
  readonly code: string;
  constructor(code: string, message?: string);
}
