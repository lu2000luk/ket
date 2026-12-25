// An integration kind's settings as a form: its JSON Schema (`integrations.kinds` config_schema, a peer Op's
// input_schema) to the kit's field specs, the values in effect, and a form's changes back as config and credentials.
import { type MessageKey, t } from "@/lib/i18n";
import type { FieldSpec } from "./kit";

/** The message `key`, or `fallback` for names the server adds first. */
export const label = (key: string, fallback: string) => {
  const s = t(key as MessageKey);
  return s === undefined ? fallback : s;
};

export interface Prop {
  type?: string;
  title?: string;
  description?: string;
  enum?: string[];
  format?: string;
  writeOnly?: boolean;
  default?: unknown;
  minimum?: number;
  maximum?: number;
  examples?: unknown[];
  items?: Prop;
  /** An optional setting the create form shows at once instead of behind its chip. */
  "x-open"?: boolean;
}
export interface KindSchema {
  properties?: Record<string, Prop>;
  required?: string[];
}

export const secretKeys = (schema: KindSchema | undefined) =>
  Object.entries(schema?.properties ?? {})
    .filter(([, p]) => p.writeOnly)
    .map(([k]) => k);

/**
 * The form fields of a kind's settings: credentials (`writeOnly`) as secret inputs (empty keeps the stored value),
 * enums as selects, arrays of an enum as a picker, other arrays as one value per line, objects as JSON. `partial` (an
 * env override) requires nothing.
 */
export function schemaFields(
  schema: KindSchema | undefined,
  opts: { set?: string[]; partial?: boolean } = {},
): FieldSpec[] {
  const required = new Set(opts.partial ? [] : (schema?.required ?? []));
  return Object.entries(schema?.properties ?? {}).map(([name, p]) => {
    const base = {
      name,
      label: p.title ?? name,
      help: p.description,
      required: required.has(name) && !(p.writeOnly && opts.set?.includes(name)),
    };
    const optional = !required.has(name) && p.type !== "boolean";
    if (p.writeOnly)
      return {
        ...base,
        kind: "secret" as const,
        // an optional credential not stored yet waits behind its chip
        optional:
          !required.has(name) &&
          !opts.set?.includes(name) &&
          !(p["x-open"] && !opts.set && !opts.partial),
        // a stored credential keeps the kit's "leave empty to keep" placeholder
        placeholder: opts.set?.includes(name) ? undefined : "",
        help: p.description ?? t("integrations.secret_ref_help"),
      };
    if (p.enum)
      return {
        ...base,
        optional,
        kind: "select" as const,
        options: p.enum.map((v) => ({ value: v, label: v })),
      };
    if (p.type === "boolean") return { ...base, kind: "bool" as const };
    if (p.type === "integer" || p.type === "number")
      return {
        ...base,
        optional,
        kind: "number" as const,
        min: p.minimum,
        max: p.maximum,
        step: p.type === "integer" ? 1 : ("any" as const),
        placeholder: p.default === undefined ? undefined : String(p.default),
      };
    if (p.type === "array" && p.items?.enum)
      return {
        ...base,
        optional,
        kind: "multi" as const,
        options: p.items.enum.map((v) => ({ value: v, label: label(`fwd.signal.${v}`, v) })),
      };
    if (p.type === "array")
      return { ...base, optional, kind: p.items?.type === "object" ? "json" : "lines" };
    if (p.type === "object") return { ...base, optional, kind: "json" as const };
    return {
      ...base,
      optional,
      kind: "text" as const,
      wide: p.format === "uri",
      placeholder: typeof p.examples?.[0] === "string" ? p.examples[0] : undefined,
    };
  });
}

/** What is on when a config leaves it out (switches, picked signals), so a form shows and can turn off what is in effect. */
export const switchDefaults = (schema: KindSchema | undefined) =>
  Object.fromEntries(
    Object.entries(schema?.properties ?? {})
      .filter(([, p]) => p.default === true || (p.items?.enum && Array.isArray(p.default)))
      .map(([k, p]) => [k, p.default]),
  );

/** A form's changes as the Op input: credentials apart from config. */
export function splitChanges(schema: KindSchema | undefined, changes: Record<string, unknown>) {
  const secrets = new Set(secretKeys(schema));
  const props = schema?.properties ?? {};
  const config: Record<string, unknown> = {};
  const credentials: Record<string, unknown> = {};
  const rest: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(changes)) {
    if (secrets.has(k)) credentials[k] = v;
    else if (k in props) config[k] = v;
    else rest[k] = v;
  }
  return {
    ...rest,
    ...(Object.keys(config).length ? { config } : {}),
    ...(Object.keys(credentials).length ? { credentials } : {}),
  };
}
