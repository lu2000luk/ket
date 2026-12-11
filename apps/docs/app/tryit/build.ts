// Build step for the script, webhook and env panels (30 §8.6–§8.8): the hook catalog the runner needs (ctx types,
// op allowlists, effects, deadlines), the runnable examples with their presets (owner examples and recipes), the
// env var catalog and the webhook body envelope, as small per-version files the panels load on first open.
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import type { Family } from "../runner/core.ts";
import type { Example, Preset } from "../runner/presets.ts";

type Obj = Record<string, unknown>;

export interface EnvVar {
  name: string;
  type: string;
  default: string | null;
  values: string[] | null;
  secret: boolean;
  /** always, or only when another variable has a value (`"when KET_ANALYTICS_DB=doris"` in the catalog) */
  required: boolean | { name: string; value: string };
  group: string;
}

export interface TryitData {
  hooks: { families: Family[]; background_ms: number };
  examples: Example[];
  config: { vars: EnvVar[] };
  webhooks: { envelope: Obj };
}

const readJson = (file: string): Obj | null =>
  existsSync(file) ? (JSON.parse(readFileSync(file, "utf8")) as Obj) : null;

function requiredOf(r: unknown): EnvVar["required"] {
  const m = typeof r === "string" ? /^when (\w+)=(\S+)$/.exec(r) : null;
  return m ? { name: m[1], value: m[2] } : r === true;
}

/** Every `tryit.json` preset file: the owner examples' and one per recipe folder. */
function presetFiles(repoRoot: string): string[] {
  const out = [join(repoRoot, "packages", "script-types", "examples", "tryit.json")];
  const recipes = join(repoRoot, "docs", "recipes");
  if (existsSync(recipes))
    for (const d of readdirSync(recipes, { withFileTypes: true }))
      if (d.isDirectory()) out.push(join(recipes, d.name, "tryit.json"));
  return out.filter((f) => existsSync(f));
}

/** The runnable examples: each preset with its script's source. */
export function loadExamples(repoRoot: string): Example[] {
  const out: Example[] = [];
  for (const file of presetFiles(repoRoot)) {
    const presets = readJson(file) as Record<string, Preset>;
    for (const [script, p] of Object.entries(presets)) {
      const path = join(dirname(file), script);
      out.push({
        ...p,
        file: relative(repoRoot, path).replaceAll("\\", "/"),
        code: readFileSync(path, "utf8"),
      });
    }
  }
  return out;
}

export function buildTryit(repoRoot: string): TryitData {
  const hooks = readJson(join(repoRoot, "packages", "script-types", "hooks.json")) ?? {};
  const families = ((hooks.families ?? []) as Obj[]).map((f) => {
    const sync = (f.sync ?? {}) as Obj;
    const ops = (f.ops_allowed ?? {}) as Obj;
    return {
      id: String(f.id),
      ctx_schema: String(f.ctx_schema ?? ""),
      no_background: Boolean(f.no_background),
      sync: {
        default_timeout_ms: (sync.default_timeout_ms as number | null) ?? null,
        decide_default_timeout_ms: (sync.decide_default_timeout_ms as number | null) ?? null,
        effects_allowed: (sync.effects_allowed as string[]) ?? [],
      },
      background: {
        effects_allowed: ((f.background as Obj | undefined)?.effects_allowed as string[]) ?? [],
      },
      ops_allowed: {
        sync: (ops.sync as string[]) ?? [],
        background: (ops.background as string[]) ?? [],
      },
    } satisfies Family;
  });
  const data = join(repoRoot, "docs", "reference", "data");
  const vars = ((readJson(join(data, "config.json"))?.vars ?? []) as Obj[]).map((v) => ({
    name: String(v.name),
    type: String(v.type),
    default: v.default == null ? null : String(v.default),
    values: Array.isArray(v.values) ? v.values.map(String) : null,
    secret: Boolean(v.secret),
    required: requiredOf(v.required),
    group: String(v.group ?? ""),
  }));
  return {
    hooks: {
      families,
      background_ms:
        ((hooks.background_timeouts as Obj | undefined)?.default_timeout_ms as number) ?? 30_000,
    },
    examples: loadExamples(repoRoot),
    config: { vars },
    webhooks: {
      envelope: ((readJson(join(data, "webhook-events.json"))?.envelope as Obj | undefined)
        ?.example ?? {}) as Obj,
    },
  };
}

export function writeTryit(t: TryitData, outDir: string) {
  mkdirSync(outDir, { recursive: true });
  for (const [name, v] of Object.entries(t))
    writeFileSync(join(outDir, `${name}.json`), JSON.stringify(v));
}
