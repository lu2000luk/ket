// The `.env` validator of the env vars page (30 §8.8): each line against the env var catalog
// (`docs/reference/data/config.json`, from `Ket.Config`), with `Ket.Config`'s own messages where a type has one,
// then the effective configuration with the defaults filled in.
import type { EnvVar } from "./build.ts";

export interface EnvProblem {
  line: number;
  name: string;
  level: "error" | "warn";
  message: string;
}

export interface Effective {
  name: string;
  value: string;
  source: "set" | "default";
  secret: boolean;
}

export interface EnvReport {
  problems: EnvProblem[];
  effective: Effective[];
}

/** `Ket.Repo.schemes()` (a test keeps the two equal). */
export const DB_SCHEMES = ["postgres", "postgresql", "file", "libsql", "libsql+replica"];

const int = (v: string) => /^-?\d+$/.test(v);

/** `Ket.Config`'s message when `value` is not a valid `type`, else null (types it leaves open pass). */
export function typeError(v: EnvVar, value: string): string | null {
  if (v.values?.length) {
    return v.values.includes(value) || v.values.includes(value.toLowerCase())
      ? null
      : `one of ${v.values.join(", ")}`;
  }
  const bounds = /^integer (\d+)–(\d+)$/.exec(v.type);
  if (bounds) {
    const [min, max] = [Number(bounds[1]), Number(bounds[2])];
    return int(value) && Number(value) >= min && Number(value) <= max
      ? null
      : `an integer from ${min} to ${max}`;
  }
  switch (v.type) {
    case "boolean":
      return value === "true" || value === "false" ? null : "true or false";
    case "port":
      return int(value) && Number(value) >= 0 && Number(value) <= 65_535
        ? null
        : "an integer port between 0 and 65535";
    case "integer ≥ 1":
      return int(value) && Number(value) > 0 ? null : "a positive integer";
    case "integer ≥ 0":
      return int(value) && Number(value) >= 0 ? null : "a non-negative integer";
    case "number 0–1": {
      const n = Number(value);
      return value !== "" && Number.isFinite(n) && n >= 0 && n <= 1 ? null : "a number from 0 to 1";
    }
    case "absolute path":
      return value.startsWith("/") ? null : "an absolute path";
    case "storage URL":
      return value.startsWith("file:///") ? null : "file:///<absolute dir>";
    case "URL":
      return /^[a-z][a-z0-9+.-]*:\/\/[^/:?#]+/i.test(value)
        ? null
        : "a URL like scheme://host[:port]/path";
    case "instance, public or URL":
      return value === "instance" || value === "public" || /^https?:\/\/[^/:?#]+/i.test(value)
        ? null
        : "instance, public or an http(s) URL";
    case "database URL": {
      if (value.startsWith("file:/")) return null;
      const m = /^([a-z][a-z0-9+.-]*):\/\/([^/?#]*)/i.exec(value);
      return m && DB_SCHEMES.includes(m[1]) && (m[1] === "file" || m[2] !== "")
        ? null
        : `a URL with scheme ${DB_SCHEMES.join(", ")}`;
    }
    default:
      return null;
  }
}

/** One `.env` line → name and value (`export`, quotes and trailing comments as compose reads them), or null. */
export function parseLine(raw: string): { name: string; value: string } | null {
  const line = raw.trim();
  if (!line || line.startsWith("#")) return null;
  const m = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/.exec(line);
  if (!m) return { name: "", value: line };
  let value = m[2];
  const q = value[0];
  if ((q === '"' || q === "'") && value.lastIndexOf(q) > 0)
    value = value.slice(1, value.lastIndexOf(q));
  else value = value.replace(/\s+#.*$/, "").trim();
  return { name: m[1], value };
}

/** The closest catalog name (a typo hint), or null. */
function closest(name: string, vars: EnvVar[]): string | null {
  const dist = (a: string, b: string) => {
    const d = Array.from({ length: b.length + 1 }, (_, i) => i);
    for (let i = 1; i <= a.length; i++) {
      let prev = d[0];
      d[0] = i;
      for (let j = 1; j <= b.length; j++) {
        const t = d[j];
        d[j] = Math.min(d[j] + 1, d[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
        prev = t;
      }
    }
    return d[b.length];
  };
  let best: [string, number] | null = null;
  for (const v of vars) {
    const n = dist(name, v.name);
    if (n <= 3 && (!best || n < best[1])) best = [v.name, n];
  }
  return best?.[0] ?? null;
}

export function checkEnv(text: string, vars: EnvVar[]): EnvReport {
  const byName = new Map(vars.map((v) => [v.name, v]));
  const problems: EnvProblem[] = [];
  const set = new Map<string, string>();
  text.split(/\r?\n/).forEach((raw, i) => {
    const p = parseLine(raw);
    if (!p) return;
    const line = i + 1;
    if (!p.name) {
      problems.push({ line, name: "", level: "error", message: "not a NAME=value line" });
      return;
    }
    if (set.has(p.name))
      problems.push({
        line,
        name: p.name,
        level: "warn",
        message: "set twice: the last value wins",
      });
    set.set(p.name, p.value);
    const v = byName.get(p.name);
    if (!v) {
      if (!p.name.startsWith("KET_")) return; // other services' variables in a shared .env
      const hint = closest(p.name, vars);
      problems.push({
        line,
        name: p.name,
        level: "error",
        message: hint ? `unknown variable; did you mean ${hint}?` : "unknown variable",
      });
      return;
    }
    if (p.value === "") return;
    const err = typeError(v, p.value);
    if (err) problems.push({ line, name: p.name, level: "error", message: `must be ${err}` });
    if (v.secret)
      problems.push({
        line,
        name: p.name,
        level: "warn",
        message: "a secret in plain env: keep it in a file of KET_SECRETS_DIR",
      });
  });
  // a secret can come from its file in KET_SECRETS_DIR instead
  const secretsDir = Boolean(set.get("KET_SECRETS_DIR"));
  const current = (name: string) => set.get(name) || byName.get(name)?.default || "";
  for (const v of vars) {
    const r = v.required;
    if (!r || set.get(v.name) || (v.secret && secretsDir)) continue;
    if (r === true)
      problems.push({ line: 0, name: v.name, level: "error", message: "required and not set" });
    else if (current(r.name) === r.value)
      problems.push({
        line: 0,
        name: v.name,
        level: "error",
        message: `required when ${r.name}=${r.value}`,
      });
  }
  const effective: Effective[] = [];
  for (const v of vars) {
    const value = set.get(v.name);
    if (value !== undefined && value !== "")
      effective.push({ name: v.name, value, source: "set", secret: v.secret });
    else if (v.default !== null)
      effective.push({ name: v.name, value: v.default, source: "default", secret: v.secret });
  }
  return { problems, effective };
}
