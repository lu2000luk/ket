// Script editor helpers (08 §2.4, 03 §9, §21): repo layout, version builds, version keys, JSON fields.
import type { OpName, OpOutput, Schemas } from "@ket/api";
import type { Api } from "./api";
import { t } from "./i18n";

/** The output type of Op `N`, from the generated @ket/api types. */
export type Out<N extends OpName> = OpOutput<N>;
export type Script = Schemas["Script"];
export type ScriptVersion = Schemas["ScriptVersion"];
export type Deployment = Schemas["ScriptDeployment"];
export type DeployRequest = Schemas["DeployRequest"];
export type Diagnostic = {
  source?: string;
  severity?: string;
  message?: string;
  file?: string;
  line?: number;
  column?: number;
};

/** The script's directory in the project repo (03 §21.3). */
export const scriptDir = (slug: string) => `scripts/${slug}`;
/** The environment's branch (`env/<slug>`): a commit there is a deploy (03 §21.1). */
export const envBranch = (envSlug: string) => `env/${envSlug}`;
export const isEnvBranch = (b: string) => b.startsWith("env/");

/** A branch flag variant value's branch for `slug`: `scripts[slug] ?? base`, a string is `{base}` (03 §21.7). */
function variantBranch(v: unknown, slug: string): string | null {
  if (typeof v === "string") return v;
  if (!v || typeof v !== "object") return null;
  const o = v as { base?: unknown; scripts?: Record<string, unknown> };
  const own = o.scripts?.[slug];
  return typeof own === "string" ? own : typeof o.base === "string" ? o.base : null;
}

/** Whether a branch scope selector (`<script-glob>` or `<script-glob>#<hook-glob>`, glob `*`) covers `slug`. */
function scopeCovers(selector: string, slug: string): boolean {
  const glob = selector.split("#")[0];
  const re = glob.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*");
  return new RegExp(`^${re}$`).test(slug);
}

export interface BranchRoute {
  key: string;
  name: string;
  enabled: boolean;
  /** the variants that route `slug` to the branch */
  variants: string[];
}

/**
 * The branch flags of an environment that can route `slug` to `branch` (R-15, 03 §21.7): flags whose scope covers
 * the script and which have a variant naming the branch. A preview only: the server decides per invocation.
 */
export function branchRoutes(
  flags: Schemas["EnvFlag"][],
  slug: string,
  branch: string,
): BranchRoute[] {
  return flags
    .filter((f) => f.value_type === "branch" && !f.archived_at)
    .filter((f) => (f.branch_scope ?? []).some((s) => scopeCovers(s, slug)))
    .map((f) => ({
      key: f.key ?? "",
      name: f.name ?? f.key ?? "",
      enabled: f.enabled !== false,
      variants: ((f.variants ?? []) as { key?: string; value?: unknown }[])
        .filter((v) => variantBranch(v.value, slug) === branch)
        .map((v) => v.key ?? ""),
    }))
    .filter((r) => r.variants.length > 0);
}

/** The git provider named by a remote URL's host, or null when the host does not say (self-hosted, unparsable). */
export function gitKindFromUrl(url: string): "github" | "gitlab" | "gitea" | null {
  let host: string;
  try {
    host = new URL(url).hostname.toLowerCase();
  } catch {
    return null;
  }
  if (host === "github.com" || host.endsWith(".github.com")) return "github";
  if (/(^|[.-])gitlab([.-]|$)/.test(host)) return "gitlab";
  if (/(^|[.-])(gitea|codeberg)([.-]|$)/.test(host)) return "gitea";
  return null;
}

const SOURCE = /\.(ts|js|mts|mjs|tsx|jsx|json|ex)$/;

/** Monaco language of a file path. */
export function languageOf(path: string): string {
  if (/\.(ts|mts|tsx)$/.test(path)) return "typescript";
  if (/\.(js|mjs|jsx)$/.test(path)) return "javascript";
  if (path.endsWith(".json") || path.endsWith(".lock")) return "json";
  if (path.endsWith(".md")) return "markdown";
  if (path.endsWith(".ex") || path.endsWith(".exs")) return "elixir";
  return "plaintext";
}

/** What runs a script, as shown in badges and filters. */
export const runtimeLabel = (r: Script["runtime"]) =>
  r === "elixir" ? "Elixir" : r === "external" ? t("scripts.external") : "JS";

/** The one source file of a script with runtime `external` (12 §5.1): its hooks and where they are sent. */
export const EXTERNAL_FILE = "ket.external.json";

export interface ExternalHook {
  id: string;
  durable?: boolean;
  cron?: string;
  timezone?: string;
  node?: { name?: string; outputs?: string[]; [k: string]: unknown };
  [k: string]: unknown;
}
export interface ExternalManifest {
  hooks: ExternalHook[];
  external: {
    integration?: string;
    path?: string;
    url?: string;
    target?: "script" | "flow" | "route";
    mode?: "async" | "reply";
    timeout_ms?: number;
    pii?: "masked" | "full";
    [k: string]: unknown;
  };
  [k: string]: unknown;
}

/** `ket.external.json` as the form reads it, or null when the text has another shape (only the JSON view shows it). */
export function parseExternal(text: string): ExternalManifest | null {
  const v = parseObject(text);
  if (!v) return null;
  const hooks = v.hooks ?? [];
  const external = v.external ?? {};
  if (!Array.isArray(hooks) || typeof external !== "object" || Array.isArray(external)) return null;
  if (hooks.some((h) => !h || typeof h !== "object" || typeof h.id !== "string")) return null;
  return { ...v, hooks, external } as ExternalManifest;
}

export const serializeExternal = (m: ExternalManifest) => `${JSON.stringify(m, null, 2)}\n`;

/** The address of a script's calls on an install (`Ket.Integrations.ScriptSource.endpoint/3`), without its query. */
export function externalUrl(
  kind: string,
  config: Record<string, unknown>,
  ext: ExternalManifest["external"],
  test = false,
): string | null {
  const base = String(config.base_url ?? config.url ?? "").replace(/\/+$/, "");
  const path = (ext.path ?? "").replace(/^\/+/, "");
  const reply = ext.mode === "reply";
  if (kind === "workflow") return ext.url || base || null;
  if (kind === "activepieces")
    // on the path: the URL may have a query
    return ext.url ? (reply ? ext.url.replace(/(?:\/sync)?(?=\?|$)/, "/sync") : ext.url) : null;
  if (!base || !path) return null;
  if (kind === "n8n") return `${base}/${test ? "webhook-test" : "webhook"}/${path}`;
  if (kind === "node_red")
    return `${base}${String(config.http_node_root ?? "").replace(/\/+$/, "")}/${path}`;
  if (kind !== "windmill") return null;
  if (ext.target === "route") return `${base}/api/r/${path}`;
  const run = reply ? "run_wait_result" : "run";
  return `${base}/api/w/${config.workspace ?? ""}/jobs/${run}/${ext.target === "flow" ? "f" : "p"}/${path}`;
}

/** The files of a new script (03 §21.3 layout: script.json + the entry). */
export type HookFamily = Schemas["ScriptHookFamily"];

// a readable stand-in for an argument the hook id does not give (no key: the family row of the catalog)
const SAMPLE_ARG: Record<string, string> = { spec: "GET /hello", expr: "0 * * * *" };
// stand-ins written as code, not as a string (a custom journey node's definition)
const SAMPLE_CODE: Record<string, string> = { def: '{ name: "My node", outputs: ["next"] }' };
const ARGS = /\(([^)]*)\)/g;

/**
 * The script-API path that registers hook `family` (its `api`, e.g. `events.event(name).trigger`) with `key` in
 * place of the arguments: one argument takes the whole key, several split it on `:` (`schedules.cron:nightly`).
 */
export function hookPath(family: HookFamily, key: string | null | undefined, background: boolean) {
  const api = family.api ?? family.id ?? "";
  const count = [...api.matchAll(ARGS)].flatMap((m) => (m[1] ?? "").split(",")).length;
  const parts = !key ? [] : count === 1 ? [key] : key.split(":");
  let i = 0;
  const path = api.replace(
    ARGS,
    (_, list: string) =>
      `(${list
        .split(",")
        .map((a) => {
          const part = parts[i++];
          const name = a.trim();
          if (part == null && SAMPLE_CODE[name]) return SAMPLE_CODE[name];
          return JSON.stringify(part ?? SAMPLE_ARG[name] ?? name);
        })
        .join(", ")})`,
  );
  return background ? `${path}.background` : path;
}

/** `<family>[.background][:<key>]` → its parts; the key is everything after the first `:`. */
export function parseHookId(id: string) {
  const at = id.indexOf(":");
  const base = at < 0 ? id : id.slice(0, at);
  const background = base.endsWith(".background");
  return {
    family: background ? base.slice(0, -".background".length) : base,
    background,
    key: at < 0 ? null : id.slice(at + 1),
  };
}

/** The TypeScript signature of a handler: `(ctx: EventContext) => Promise<void>`. */
export const hookSignature = (family: HookFamily, background: boolean) =>
  `(ctx: ${family.ctx_type ?? "unknown"}) => Promise<${(!background && family.result_type) || "void"}>`;

/** The job a crash alert rule's "Run a script" action calls by default (`jobs.run:crash-alert`). */
export const ALERT_JOB = "crash-alert";

/** A starter handler for one hook id, in the assignment style of the script API (03 §8). */
export function hookExample(
  family: HookFamily,
  key: string | null | undefined,
  background: boolean,
) {
  if (family.id === "jobs.run" && key === ALERT_JOB && !background)
    return [
      '// runs when a crash alert rule fires its "Run a script" action; ctx.job.args is the alert',
      `jobs.job(${JSON.stringify(ALERT_JOB)}).run = async (ctx) => {`,
      "  const alert = ctx.job.args as {",
      "    rule: { id: string; name: string };",
      "    issue: { id: string; short_id: string; title: string; level: string; priority: number };",
      "    crash: { id: string | null; release: string | null; client: string | null };",
      "    reasons: string[];",
      "    occurrences_24h: number;",
      "    users_24h: number;",
      "    link: string | null;",
      "  };",
      '  ctx.log.info("crash alert", { issue: alert.issue.short_id, reasons: alert.reasons });',
      "};",
      "",
    ].join("\n");
  const result = !background && family.result_type;
  return [
    `// ${family.fires ?? family.id}`,
    `${hookPath(family, key, background)} = async (ctx) => {`,
    `  ctx.log.info(${JSON.stringify(family.id)});`,
    ...(result ? [`  // return ${result}`] : []),
    "};",
    "",
  ].join("\n");
}

export function starterFiles(
  name: string,
  runtime: Script["runtime"] = "js",
  /** the handler code of a script made for one hook ("New script for this hook") */
  code?: string,
): Record<string, string> {
  if (runtime === "external")
    return {
      [EXTERNAL_FILE]: serializeExternal({
        hooks: [],
        external: { integration: "", mode: "async", pii: "masked" },
      }),
    };
  if (runtime === "elixir")
    return {
      "script.json": `${JSON.stringify({ name, runtime: "elixir" }, null, 2)}\n`,
      "lib/hooks.ex":
        'defmodule Hooks do\n  # hook handlers: def handle("crash.report", ctx), do: %{priority: 1}\nend\n',
    };
  return {
    "script.json": `${JSON.stringify({ name, runtime: "js" }, null, 2)}\n`,
    // assignment-style registration (03 §8: there are no onX(fn) functions)
    "index.ts":
      code ??
      `// runs on every "signup" event (hook id events.trigger:signup)\nevents.event("signup").trigger = async (ctx) => {\n  ctx.log.info("signed up", { user: ctx.user?.id ?? null });\n};\n`,
  };
}

/**
 * `script_versions.create` input from the editor files (paths relative to the script dir): source files go in
 * `files`, `package.json` in `package_json`, `script.json` gives the entry; other files are not built (03 §21.4).
 */
export function versionInput(files: Record<string, string>) {
  const out: {
    files: Record<string, string>;
    package_json?: Record<string, unknown>;
    entry?: string;
  } = { files: {} };
  for (const [path, content] of Object.entries(files)) {
    if (path === "package.json") out.package_json = parseObject(content) ?? undefined;
    else if (path === "script.json") {
      const entry = parseObject(content)?.entry;
      if (typeof entry === "string") out.entry = entry;
    } else if (SOURCE.test(path)) out.files[path] = content;
  }
  return out;
}

/**
 * `package.json` / `script.json` that are not JSON objects: the build would silently drop them (no deps, default
 * entry), so the editor reports them as diagnostics before building.
 */
export function jsonProblems(files: Record<string, string>): Diagnostic[] {
  return ["package.json", "script.json", EXTERNAL_FILE]
    .filter((p) => p in files && parseObject(files[p]) === null)
    .map((p) => ({
      source: "json",
      severity: "error",
      file: p,
      line: 1,
      column: 1,
      message: `${p} is not a valid JSON object`,
    }));
}

/** The runtime version key of a ready version in an env (`scv_<id>:<sha12>:<env_id>`, 03 §3.3). */
export function versionKey(v: ScriptVersion, envId: string): string | null {
  if (!v.id || !v.bundle_sha256) return null;
  return `${v.id}:${v.bundle_sha256.slice(0, 12)}:${envId}`;
}

/**
 * Builds the editor files as a version (deduped by tree on the server) and waits for its build. Resolves to the
 * version: `ready`, `failed` with its diagnostics (also, without a server call, for malformed package.json or
 * script.json), or still `building` when it did not finish within a minute.
 */
export async function buildVersion(
  api: Api,
  projectId: string,
  scriptId: string,
  files: Record<string, string>,
  message?: string,
): Promise<ScriptVersion> {
  const problems = jsonProblems(files);
  if (problems.length > 0) return { status: "failed", diagnostics: problems } as ScriptVersion;
  let v = await api.op<ScriptVersion>("script_versions.create", {
    project_id: projectId,
    script_id: scriptId,
    message,
    ...versionInput(files),
  });
  // a build takes seconds; each call waits up to 10 s server-side (no client timers)
  for (let i = 0; v.status === "building" && i < 6; i++)
    v = await api.op<ScriptVersion>("script_versions.get", {
      project_id: projectId,
      id: v.id,
      wait_ms: 10_000,
    });
  return v;
}

/** A JSON object from text, or null when it does not parse to one. */
export function parseObject(text: string): Record<string, unknown> | null {
  try {
    const v = JSON.parse(text);
    return v && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

export const pretty = (v: unknown) => JSON.stringify(v, null, 2) ?? "null";

/** Hook ids a version's manifest registers. */
export function manifestHooks(v: ScriptVersion | undefined): string[] {
  const hooks = (v?.manifest as { hooks?: { id?: string }[] } | undefined)?.hooks ?? [];
  return hooks.map((h) => h.id).filter((h): h is string => typeof h === "string");
}

export const shortSha = (sha?: string | null) => (sha ? sha.slice(0, 7) : "");
export const bpToPercent = (bp?: number) => (bp ?? 10_000) / 100;
export const formatUs = (us?: number) =>
  us === undefined ? "" : us >= 1000 ? `${(us / 1000).toFixed(1)} ms` : `${us} µs`;

export type VarType = "string" | "number" | "boolean" | "json";
/** A typed value from its text form (`ok: false` with the reason when it does not fit the type). */
export function parseValue(
  type: VarType,
  text: string,
): { ok: true; value: unknown } | { ok: false } {
  if (type === "string") return { ok: true, value: text };
  if (type === "number") {
    const n = Number(text);
    return text.trim() !== "" && Number.isFinite(n) ? { ok: true, value: n } : { ok: false };
  }
  if (type === "boolean")
    return text === "true" || text === "false"
      ? { ok: true, value: text === "true" }
      : { ok: false };
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch {
    return { ok: false };
  }
}
