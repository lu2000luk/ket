import type { ScopedVars } from "@grafana/data";
import { getTemplateSrv } from "@grafana/runtime";
import type { KetQuery, ParamValue } from "./types.ts";

// `{name:Type}`, but not Grafana's own `${name:format}`
const DECLARED = /(?<!\$)\{\s*([A-Za-z_]\w*)\s*:/g;
// a value that is one variable and nothing else: `$name`, `${name}` or `[[name]]`
const ONE_VARIABLE = /^(\$\w+|\$\{[^{}]+\}|\[\[[^[\]]+\]\])$/;

/** The parameters a KetQL query declares as `{name:Type}`. */
export function declaredParams(ketql: string): string[] {
  return [...new Set(Array.from(ketql.matchAll(DECLARED), (m) => m[1] as string))];
}

const escapeQuotes = (v: unknown) => String(v).replace(/\\/g, "\\\\").replace(/'/g, "\\'");

/** `$name` inside KetQL text: a multi-value variable becomes `'a','b'`; quotes are escaped so they cannot end a string. */
export function ketqlValue(value: unknown): string {
  return Array.isArray(value)
    ? value.map((v) => `'${escapeQuotes(v)}'`).join(",")
    : escapeQuotes(value);
}

function bound(text: string, scoped: ScopedVars): ParamValue {
  let raw: unknown;
  const out = getTemplateSrv().replace(text, scoped, (value: unknown) => {
    raw = value;
    return String(value);
  });
  return Array.isArray(raw) && ONE_VARIABLE.test(text) ? raw.map(String) : out;
}

function params(q: KetQuery, scoped: ScopedVars): Record<string, ParamValue> | undefined {
  const out: Record<string, ParamValue> = {};
  for (const [name, value] of Object.entries(q.params ?? {})) {
    if (Array.isArray(value)) out[name] = value;
    // a provisioned dashboard may hold a number or boolean
    else if (String(value).trim() !== "") out[name] = bound(String(value), scoped);
  }
  // `{plan:String}` with no value of its own takes the dashboard variable `plan`
  for (const name of q.queryType === "ketql" ? declaredParams(q.ketql ?? "") : []) {
    if (name in out) continue;
    const reference = `\${${name}}`;
    const value = bound(reference, scoped);
    if (value !== reference) out[name] = value;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

const list = (values: string[] | undefined, scoped: ScopedVars) =>
  values?.flatMap((v) => bound(v, scoped)).filter((v) => v !== "");

/** The query with dashboard variables filled in, as the backend runs it. */
export function interpolate(q: KetQuery, scoped: ScopedVars): KetQuery {
  const text = (v?: string) => (v === undefined ? v : getTemplateSrv().replace(v, scoped));
  return {
    ...q,
    insightId: text(q.insightId),
    ketql: q.ketql === undefined ? q.ketql : getTemplateSrv().replace(q.ketql, scoped, ketqlValue),
    params: params(q, scoped),
    timezone: text(q.timezone),
    search: text(q.search),
    kinds: list(q.kinds, scoped),
    tags: list(q.tags, scoped),
  };
}
