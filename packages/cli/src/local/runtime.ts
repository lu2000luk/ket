// The local script runtime of `ket dev` and `@ket/script-test`: build a script like the server, load it into a local
// workerd, invoke its hooks against the bridge emulator, and check results like Ket.Scripts.Dispatch does.
import { readFileSync } from "node:fs";
import { asset } from "./assets.ts";
import { type BundleOptions, bundleScript } from "./bundle.ts";
import { type Invocation, newTrace, type Trace, World } from "./emulator.ts";
import { Workerd, type WorkerdOptions } from "./workerd.ts";

type Obj = Record<string, unknown>;

export interface Family {
  id: string;
  ctx_schema: string;
  keyed: boolean;
  no_background: boolean;
  sync: {
    default_timeout_ms: number;
    decide_default_timeout_ms: number | null;
    effects_allowed: string[];
  };
  background: { effects_allowed: string[] };
  ops_allowed: { sync: string[]; background: string[] };
}
interface HooksJson {
  families: Family[];
  background_timeouts: { default_timeout_ms: number };
}

let hooksCache: HooksJson | undefined;
export const hooks = (): HooksJson =>
  (hooksCache ??= JSON.parse(readFileSync(asset("hooks.json"), "utf8")) as HooksJson);

export function family(hook: string): { family: Family | undefined; background: boolean } {
  const base = hook.replace(/:.*$/, "");
  const background = base.endsWith(".background");
  const id = background ? base.slice(0, -".background".length) : base;
  return { family: hooks().families.find((f) => f.id === id), background };
}

export interface Manifest {
  apiVersion: string;
  hooks: { id: string; options: Obj }[];
  capabilities: Obj;
  schedules: unknown[];
}

export interface Loaded {
  name: string;
  entry: string;
  key: string;
  manifest: Manifest;
  imports: string[];
  inputs: string[];
  warnings: string[];
}

export interface InvokeOptions {
  /** default: the handler's timeoutMs, else the hook variant's default (hooks.json) */
  deadlineMs?: number;
  /** ctx.env of the invocation (default env_local, "dev", development) */
  env?: { id?: string; slug?: string; kind?: string };
  /** another emulator state (e.g. a dry-run world for `--shadow`); default this runtime's */
  world?: World;
}

export interface Result {
  status: "ok" | "error" | "timeout" | "effect_rejected";
  result: unknown;
  effects: { t: string; [k: string]: unknown }[];
  logs: { level: string; msg: string; attrs?: unknown }[];
  error?: { name: string; message?: string; code?: string; stack?: string };
  /** net.fetch calls, events.trigger calls, would-do writes and every bridge op the invocation made */
  fetches: Trace["fetches"];
  triggered: Trace["triggered"];
  would_do: Trace["wouldDo"];
  ops: Trace["ops"];
  inv: string;
  wall_ms: number;
}

/** A local workerd with loaded scripts. One per dev session or test file. */
export class LocalRuntime {
  readonly world = new World();
  private scripts = new Map<string, Loaded>();
  readonly workerd: Workerd;
  private constructor(workerd: Workerd) {
    this.workerd = workerd;
  }

  static async start(o: WorkerdOptions = {}): Promise<LocalRuntime> {
    return new LocalRuntime(await Workerd.start(o));
  }

  /** (Re)builds `entry` as script `name` and loads its manifest. A rebuild gets a new version key (hot reload). */
  async load(name: string, entry: string, opts: BundleOptions = {}): Promise<Loaded> {
    const built = await bundleScript(entry, opts);
    const key = `scv_dev${name.replace(/[^A-Za-z0-9]/g, "")}:${built.hash}:env_local`;
    this.workerd.put(key, built.bundle);
    const manifest = (await this.workerd.manifest(key)) as Manifest;
    const loaded: Loaded = {
      name,
      entry,
      key,
      manifest,
      imports: built.imports,
      inputs: built.inputs,
      warnings: built.warnings,
    };
    this.scripts.set(name, loaded);
    return loaded;
  }

  list(): Loaded[] {
    return [...this.scripts.values()];
  }

  get(name: string): Loaded | undefined {
    return this.scripts.get(name);
  }

  /** The loaded script that registers `hook`, the first one when several do. */
  find(hook: string): Loaded | undefined {
    return this.list().find((s) => s.manifest.hooks.some((h) => h.id === hook));
  }

  /** Invokes `hook` of `script` (default: the script registering it) with the ctx snapshot `ctx`. */
  async invoke(
    hook: string,
    ctx: Obj,
    o: InvokeOptions & { script?: string } = {},
  ): Promise<Result> {
    const s = o.script ? this.scripts.get(o.script) : this.find(hook);
    if (!s)
      throw new Error(
        o.script ? `no script ${o.script} is loaded` : `no loaded script registers ${hook}`,
      );
    const { family: fam, background } = family(hook);
    const handler = s.manifest.hooks.find((h) => h.id === hook);
    const caps = s.manifest.capabilities;
    const decides =
      caps?.all === true || ((caps?.ai as string[] | undefined) ?? []).includes("decide");
    const variantMs = background
      ? hooks().background_timeouts.default_timeout_ms
      : ((decides ? fam?.sync.decide_default_timeout_ms : null) ??
        fam?.sync.default_timeout_ms ??
        5000);
    // locally the first invoke loads a cold isolate and nothing is tuned: a floor of 2 s keeps 50 ms AI hooks
    // from timing out on a laptop; pass deadlineMs to test the real budget
    const timeout =
      o.deadlineMs ??
      (handler?.options?.timeoutMs as number | undefined) ??
      Math.max(variantMs, 2000);
    const world = o.world ?? this.world;
    const inv: Invocation = {
      world,
      trace: newTrace(),
      hook,
      capabilities: s.manifest.capabilities ?? {},
      // 03 §6.4: a handler with deps gets a read-only bridge here too (the cache itself never applies locally)
      readOnly: !background && Array.isArray(handler?.options?.deps),
      opsAllowed: fam
        ? background
          ? fam.ops_allowed.background
          : fam.ops_allowed.sync
        : undefined,
    };
    const env = { id: "env_local", slug: "dev", kind: "development", ...o.env };
    const snap = { ...ctx, env: { ...(ctx.env as Obj), ...env } };
    const config = { v: 1, vars: world.config, models: this.models(world), clients: world.clients };
    const t0 = Date.now();
    const { status, json, id } = await this.workerd.invoke(
      s.key,
      inv,
      { env: env.id, ctx: snap, config },
      timeout,
    );
    const effects = json.effects ?? [];
    const allowed = fam
      ? background
        ? fam.background.effects_allowed
        : fam.sync.effects_allowed
      : undefined;
    const rejected = allowed && effects.find((e) => !allowed.includes(e.t));
    const error =
      status === 504
        ? { name: "DeadlineExceeded", message: `${hook} ran past its ${timeout} ms deadline` }
        : rejected
          ? { name: "EffectRejected", message: `effect ${rejected.t} is not allowed in ${hook}` }
          : json.error;
    return {
      status:
        status === 504 ? "timeout" : rejected ? "effect_rejected" : json.error ? "error" : "ok",
      result: json.result ?? null,
      effects: rejected ? [] : effects,
      logs: [...(json.logs ?? []), ...(inv.trace.lateLogs as Result["logs"])],
      ...(error ? { error } : {}),
      fetches: inv.trace.fetches,
      triggered: inv.trace.triggered,
      would_do: inv.trace.wouldDo,
      ops: inv.trace.ops,
      inv: id,
      wall_ms: Date.now() - t0,
    };
  }

  private models(world: World) {
    // `id` is the late-bound alias placeholder (R-27); a configured `id` is the target, shown as resolvedId
    return world.models.map((m) => ({
      provider: "local",
      apiType: "openai",
      model: m.alias,
      usageDescription: null,
      tags: [],
      contextWindow: 128_000,
      pricing: { inputPerMTokMicros: 0, outputPerMTokMicros: 0 },
      ...m,
      id: `$$ket:alias=${m.alias}`,
      resolvedId: m.id ?? `mdl_${m.alias}`,
    }));
  }

  stop() {
    return this.workerd.stop();
  }
}
