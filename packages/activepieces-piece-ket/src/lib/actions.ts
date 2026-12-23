import {
  type Action,
  createAction,
  type InputPropertyMap,
  Property,
} from "@activepieces/pieces-framework";
import { lists, actions as specs } from "./actions.gen";
import { type Auth, type Connection, connection, ketAuth, sender } from "./client";
import { type Json, KetError, problem } from "./external-script.gen";
import type { ActionSpec, Field } from "./spec";

type Method = Parameters<ReturnType<typeof sender>>[0];

const CREDENTIAL: Record<string, keyof Connection> = {
  env_id: "envId",
  project_id: "projectId",
  org_id: "orgId",
};

const fill = (path: string, value: (param: string) => unknown) =>
  path.replace(/\{(\w+)\}/g, (_, param: string) => encodeURIComponent(String(value(param))));

/** `$projectId` of a spec's constants is the connection's. */
const constants = (o: Json | undefined, c: Connection): Json =>
  Object.fromEntries(
    Object.entries(o ?? {}).map(([k, v]) => [
      k,
      typeof v === "string" && v.startsWith("$") ? c[v.slice(1) as keyof Connection] : v,
    ]),
  );

/** Sets `events[0].event` in `target`. */
function put(target: Json, path: string, value: unknown) {
  const keys = path.split(/[.[\]]+/).filter(Boolean);
  let at = target;
  keys.forEach((key, i) => {
    if (i === keys.length - 1) {
      at[key] = value;
      return;
    }
    at[key] ??= /^\d+$/.test(keys[i + 1]) ? [] : {};
    at = at[key] as Json;
  });
}

function parsed(f: Field, value: unknown) {
  if (f.type === "dateTime") return new Date(String(value)).toISOString();
  if (f.type !== "json" || typeof value !== "string") return value;
  try {
    return JSON.parse(value);
  } catch {
    throw new KetError(`${f.label} is not valid JSON. Text needs quotes, as in "gold".`);
  }
}

/** Runs `spec` with the values of its fields. */
export async function run(spec: ActionSpec, c: Connection, values: Json): Promise<unknown> {
  const params: Json = {};
  const query = constants(spec.query, c);
  // a copy: the constants of a spec are shared by every run
  const body = structuredClone(constants(spec.body, c));
  for (const f of spec.fields) {
    const value = values[f.name];
    if (value === undefined || value === null || value === "") continue;
    const [, where, name] = /^(\w+)\.(.+)$/.exec(f.at) ?? [];
    if (where === "path") params[name] = value;
    else put(where === "query" ? query : body, name, parsed(f, value));
  }
  const search = new URLSearchParams(
    Object.entries(query).map(([k, v]) => [k, String(v)]),
  ).toString();
  const path = fill(spec.path, (p) => (CREDENTIAL[p] ? c[CREDENTIAL[p]] : params[p]));
  const res = await sender(c)(
    spec.method as Method,
    `${path}${search && `?${search}`}`,
    spec.method === "GET" || spec.method === "DELETE" ? undefined : body,
  );
  if (res.status < 200 || res.status > 299) throw problem(res.status, res.body);
  return spec.root ? (res.body as Json)[spec.root] : res.body;
}

function dropdown(f: Field, load: string) {
  const list = lists[load];
  return Property.Dropdown<string, boolean, typeof ketAuth>({
    auth: ketAuth,
    displayName: f.label,
    description: f.description,
    required: f.required === true,
    refreshers: [],
    options: async ({ auth }) => {
      if (!auth) return { disabled: true, options: [], placeholder: "Connect Ket first" };
      const c = connection(auth as Auth);
      const res = await sender(c)(
        "GET",
        `${fill(list.path, (p) => c[CREDENTIAL[p]])}?limit=${list.limit}`,
      );
      if (res.status !== 200) {
        return { disabled: true, options: [], placeholder: problem(res.status, res.body).message };
      }
      const rows = (res.body as Json)[list.root] as Json[];
      return {
        options: rows.map((r) => ({ label: String(r[list.label]), value: String(r[list.value]) })),
      };
    },
  });
}

function property(f: Field) {
  const base = {
    displayName: f.label,
    description: f.description ?? (f.placeholder ? `For example ${f.placeholder}` : undefined),
    required: f.required === true,
    defaultValue: f.default as never,
  };
  if (Array.isArray(f.type)) {
    const options = f.type.map(([value, label]) => ({ value, label }));
    return Property.StaticDropdown({ ...base, options: { options } });
  }
  if (typeof f.type === "object") return dropdown(f, f.type.load);
  switch (f.type) {
    case "number":
      return Property.Number(base);
    case "boolean":
      return Property.Checkbox(base);
    case "dateTime":
      return Property.DateTime(base);
    case "json":
      // any JSON value, which Property.Json (objects and arrays) refuses
      return f.required ? Property.LongText(base) : Property.Json(base);
    default:
      return Property.ShortText(base);
  }
}

export const actions: Action[] = specs.map((spec) =>
  createAction({
    auth: ketAuth,
    name: spec.name,
    displayName: spec.displayName,
    description: spec.description,
    props: Object.fromEntries(spec.fields.map((f) => [f.name, property(f)])) as InputPropertyMap,
    run: ({ auth, propsValue }) => run(spec, connection(auth), propsValue as Json),
  }),
);
