// The mock's stateful store (30 §8.3, answer 1): Ops named `<resource>.list|get|create|update|delete` (and the
// `<resource>.<sub>_list` forms) whose answers carry a TypeID act on one in-memory list per resource, seeded from the
// union of the Op examples' response objects, so a create shows up in the next list. Settings-like resources (a
// get and an update answering one object without an id) keep that object. Answers are fitted to each Op's response
// schema, so a summary list never shows fields its schema does not have.
import { hash, isTypeId, prefixOf, prng, typeId } from "./ids.ts";
import { type SampleCtx, sample } from "./sample.ts";
import { isObj, resolve, typeMatches } from "./schema.ts";
import type { MockOp, MockTag, Obj, Schema } from "./types.ts";

export type Verb = "list" | "get" | "create" | "update" | "delete";
// the fields a path's id param may name besides `id` (keys, slugs and names are accepted wherever ids are)
const IDENT = ["id", "key", "slug", "name", "path", "item"];
const VERB = /^(.*)\.(?:(\w+)_)?(list|get|create|update|delete)$/;

/** `flags.get` → `{resource: "flags", verb: "get"}`; `ai.dataset_items_list` → `ai.dataset_items`. */
export function verbOf(opId: string): { resource: string; verb: Verb } | null {
  const m = VERB.exec(opId);
  return m ? { resource: m[2] ? `${m[1]}.${m[2]}` : m[1], verb: m[3] as Verb } : null;
}

/** Where an Op's answer holds its entity: the root (`""`), a key, or (lists) the key of the items array. */
type At = { entity: string } | { items: string } | null;

const pathParams = (path: string) => [...path.matchAll(/\{(\w+)\}/g)].map((m) => m[1]);

/** The singular of a resource's last name segment (`ai_virtual_keys` → `ai_virtual_key`). */
const singular = (resource: string) =>
  resource.slice(resource.lastIndexOf(".") + 1).replace(/(?:es|s)$/, "");

// an entity under a key counts only when the key names the resource (`{source: …}` for release_sources), so a
// related object (a config's last version) is not mistaken for it
function locate(op: MockOp, output: unknown, resource = ""): At {
  if (!isObj(output)) return null;
  if (op.page && Array.isArray(output[op.page.items])) return { items: op.page.items };
  if (isTypeId(output.id)) return { entity: "" };
  for (const [k, v] of Object.entries(output)) {
    if (Array.isArray(v) && v.length && v.every((x) => isObj(x) && isTypeId(x.id)))
      return { items: k };
    if (
      isObj(v) &&
      isTypeId(v.id) &&
      (!resource || singular(resource).endsWith(k.replace(/s$/, "")))
    )
      return { entity: k };
  }
  return null;
}

export interface Resource {
  key: string;
  ops: Partial<Record<Verb, MockOp>>;
  prefix: string | null;
  /** scope params (in the list or create path), shared by every entity of a list */
  scope: string[];
  singleton: boolean;
  seeds: Obj[];
}

// a later seed sharing an earlier one's id gets its own (stable) id, so ids and cursors name one entity
function unique(seeds: Obj[]): Obj[] {
  const seen = new Set<string>();
  for (const e of seeds) {
    const id = e.id as string;
    if (seen.has(id))
      e.id = typeId(
        prefixOf(id),
        Date.UTC(2026, 0, 1),
        prng(hash(`${id} ${e.key ?? e.slug ?? e.name ?? seen.size}`)),
      );
    seen.add(e.id as string);
  }
  return seeds;
}

/** The resources of a tag (empty for Ops that do not fit the pattern). */
export function resources(tag: MockTag): Map<string, Resource> {
  const groups = new Map<string, Partial<Record<Verb, MockOp>>>();
  for (const op of Object.values(tag.ops)) {
    const v = verbOf(op.id);
    if (!v) continue;
    const g = groups.get(v.resource) ?? {};
    g[v.verb] = op;
    groups.set(v.resource, g);
  }
  const out = new Map<string, Resource>();
  for (const [name, ops] of groups) {
    if (Object.keys(ops).length < 2) continue;
    const seeds = new Map<string, Obj>();
    let prefix: string | null = null;
    let singleton: Obj | null = null;
    for (const op of Object.values(ops)) {
      if (!op) continue;
      for (const ex of op.examples) {
        const at = locate(op, ex.output, name);
        const o = ex.output as Obj;
        const found =
          at && "items" in at
            ? (o[at.items] as Obj[])
            : at
              ? [(at.entity ? o[at.entity] : o) as Obj]
              : [];
        for (const e of found) {
          if (!isObj(e) || !isTypeId(e.id)) continue;
          const id = e.id;
          if ((op === ops.get || op === ops.create || op === ops.update) && !prefix)
            prefix = prefixOf(id);
          // examples reuse one id for different objects: the readable key tells them apart
          const k = `${id} ${e.key ?? e.slug ?? e.name ?? ""}`;
          seeds.set(k, { ...(seeds.get(k) ?? {}), ...structuredClone(e) });
        }
        if (!at && isObj(ex.output) && (op === ops.get || op === ops.update) && !singleton)
          singleton = structuredClone(ex.output as Obj);
      }
    }
    prefix ??= [...seeds.values()].map((e) => prefixOf(e.id as string))[0] ?? null;
    const scopeOp = ops.list ?? ops.create;
    const one = ops.get ?? ops.update ?? ops.delete;
    // a get answering a plain object (no id) makes a settings-like resource, whatever its update returns
    const getPlain =
      !!ops.get && !ops.get.examples.some((ex) => ops.get && locate(ops.get, ex.output, name));
    const isSingleton =
      (getPlain || !seeds.size) && singleton !== null && !!ops.get && !!ops.update;
    if (getPlain && !isSingleton) continue;
    if (!seeds.size && !isSingleton) continue;
    out.set(name, {
      key: `${tag.tag}/${name}`,
      ops,
      prefix,
      scope: scopeOp ? pathParams(scopeOp.path) : pathParams(one?.path ?? "").slice(0, -1),
      singleton: isSingleton,
      seeds:
        isSingleton && singleton
          ? [singleton]
          : unique(
              [...seeds.values()].filter((e) => !prefix || prefixOf(e.id as string) === prefix),
            ),
    });
  }
  return out;
}

export interface StoreState {
  /** resource key → its entities, once changed */
  lists: Record<string, Obj[]>;
}

export interface StoreEnv {
  state: StoreState;
  schemas: Record<string, Schema>;
  ctx: SampleCtx;
  now: () => number;
  rand: () => number;
}

export type StoreAnswer =
  | { ok: true; output: unknown }
  | { ok: false; code: "not_found"; message: string; details: Obj };

const PENDING = new Set(["queued", "running", "pending", "started", "in_progress"]);
const DONE = ["done", "succeeded", "completed", "finished", "ready", "ok", "success"];
const DONE_AT = "__mock_done_at";
const DONE_PATCH = "__mock_done";
// a long-running Op's job completes this many ms after it started (30 §8.3)
export const JOB_MS = 3000;

/** Answers `op` from the store, or null when the Op does not act on a resource (the caller falls back). A dry run
 * (`commit` false) answers the same without changing anything. */
export function storeAnswer(
  res: Resource,
  verb: Verb,
  op: MockOp,
  input: Obj,
  env: StoreEnv,
  commit: boolean,
): StoreAnswer | null {
  const template = op.examples[0]?.output;
  const name = res.key.slice(res.key.indexOf("/") + 1);
  const at: At = res.singleton ? { entity: "" } : locate(op, template, name);
  if (!at || (verb === "list") !== "items" in at || (!isObj(template) && !res.singleton))
    return null;
  const stored = env.state.lists[res.key];
  const mutating = verb !== "list" && verb !== "get";
  const list = stored && (commit || !mutating) ? stored : structuredClone(stored ?? res.seeds);
  const save = () => {
    if (commit) env.state.lists[res.key] = list;
  };
  const now = env.now();
  for (const e of list) settle(e, now);
  // `id` in a parent path names the parent, not this entity's own id field
  const inScope = (e: Obj) =>
    res.scope.every((p) => p === "id" || !(p in e) || input[p] === undefined || e[p] === input[p]);
  const idParam = pathParams(op.path)
    .filter((p) => !res.scope.includes(p))
    .pop();
  const target = () => {
    if (res.singleton) return list.find(inScope) ?? null;
    // no id in the path: the one object of its scope (`/projects/{project_id}/release-source`)
    if (!idParam) return list.find(inScope) ?? null;
    const v = input[idParam];
    if (v === undefined) return null;
    return list.find((e) => inScope(e) && [idParam, ...IDENT].some((k) => e[k] === v)) ?? null;
  };
  const missing = (): StoreAnswer => ({
    ok: false,
    code: "not_found",
    message: `${res.key.slice(res.key.indexOf("/") + 1).replace(/[._]/g, " ")}: not found`,
    details: idParam ? { [idParam]: input[idParam] } : {},
  });

  if ("items" in at) {
    const items = list.filter(inScope);
    const limit = typeof input.limit === "number" ? input.limit : defaultLimit(op);
    const after =
      typeof input.after === "string" ? items.findIndex((e) => e.id === input.after) : -1;
    const start = after + 1;
    const page = items.slice(start, start + limit);
    const out: Obj = { ...structuredClone(template as Obj) };
    out[at.items] = page;
    if (op.page)
      out[op.page.cursor] = start + limit < items.length ? (page.at(-1)?.id ?? null) : null;
    if (typeof out.total === "number") out.total = items.length;
    return { ok: true, output: out };
  }
  const place = (entity: Obj | null) =>
    at.entity === ""
      ? entity
      : { ...(isObj(template) ? structuredClone(template) : {}), [at.entity]: entity };

  if (verb === "get") {
    const e = target();
    return e ? { ok: true, output: place(e) } : missing();
  }
  if (verb === "create") {
    const e = apply(structuredClone(entityOf(template, at) ?? list[0] ?? {}), input, res);
    if (res.prefix) e.id = typeId(res.prefix, now, env.rand);
    stamp(e, now, true);
    for (const p of res.scope) if (p in e && input[p] !== undefined) e[p] = input[p];
    startJob(e, op, now, statusSchemas(res, env.schemas));
    list.unshift(e);
    save();
    return { ok: true, output: place(e) };
  }
  const e = target();
  if (!e) return missing();
  if (verb === "update") {
    const next = apply(structuredClone(e), input, res, idParam);
    if (typeof next.version === "number") next.version += 1;
    stamp(next, now, false);
    Object.assign(e, next);
    save();
    return { ok: true, output: place(next) };
  }
  list.splice(list.indexOf(e), 1);
  save();
  return { ok: true, output: at.entity === "" ? e : structuredClone(template) };
}

// the status fields' schemas of the resource's get answer, for the value a finished job shows
function statusSchemas(res: Resource, schemas: Record<string, Schema>): Record<string, Schema> {
  const get = res.ops.get;
  if (!get?.response) return {};
  let s = resolve(get.response, schemas);
  const at = locate(get, get.examples[0]?.output, res.key.slice(res.key.indexOf("/") + 1));
  if (at && "entity" in at && at.entity)
    s = resolve((s.properties as Obj | undefined)?.[at.entity] as Schema, schemas);
  return isObj(s.properties) ? (s.properties as Record<string, Schema>) : {};
}

function defaultLimit(op: MockOp): number {
  const l = (op.input.properties as Obj | undefined)?.limit;
  return isObj(l) && typeof l.default === "number" ? l.default : 50;
}

function entityOf(template: unknown, at: { entity: string }): Obj | null {
  if (!isObj(template)) return null;
  const e = at.entity === "" ? template : template[at.entity];
  return isObj(e) ? e : null;
}

/** Copies input fields onto an entity where the entity has that field with the same JSON type. */
function apply(e: Obj, input: Obj, res: Resource, skip?: string): Obj {
  for (const [k, v] of Object.entries(input)) {
    if (k === skip || k === "id" || k === "dry_run" || res.scope.includes(k) || !(k in e)) continue;
    const cur = e[k];
    const same =
      cur === null ||
      v === null ||
      (Array.isArray(cur) ? Array.isArray(v) : typeof cur === typeof v && isObj(cur) === isObj(v));
    if (same) e[k] = structuredClone(v);
  }
  return e;
}

function stamp(e: Obj, now: number, created: boolean) {
  const iso = new Date(now).toISOString();
  for (const k of created ? ["created_at", "inserted_at", "updated_at"] : ["updated_at"])
    if (typeof e[k] === "string") e[k] = iso;
  if (created && typeof e.version === "number") e.version = 1;
}

/** A long-running Op's entity in a pending status completes `JOB_MS` later (seen on the next read). */
function startJob(e: Obj, op: MockOp, now: number, fields: Record<string, Schema>) {
  if (!op.longRunning) return;
  for (const k of ["status", "backfill_status"])
    if (typeof e[k] === "string" && PENDING.has(e[k] as string)) {
      e[DONE_AT] = now + JOB_MS;
      e[DONE_PATCH] = {
        [k]: doneValue(fields[k] ?? {}),
        ...(e.finished_at === null ? { finished_at: new Date(now + JOB_MS).toISOString() } : {}),
      };
    }
}

function settle(e: Obj, now: number) {
  if (typeof e[DONE_AT] === "number" && now >= (e[DONE_AT] as number)) {
    Object.assign(e, e[DONE_PATCH] as Obj);
    delete e[DONE_AT];
    delete e[DONE_PATCH];
  }
}

/** The terminal status a field's enum allows (`done` when it has no enum). */
export function doneValue(s: Schema): string {
  const values = Array.isArray(s.enum) ? (s.enum as unknown[]).map(String) : [];
  return DONE.find((d) => values.includes(d)) ?? values.find((v) => !PENDING.has(v)) ?? "done";
}

/**
 * Fits a value to a schema: object properties the schema lists, from the value, else the template (the example
 * at the same place), else a sample for a required one; other keys only when the schema allows them; wrong types
 * replaced the same way. Store-internal keys never leave.
 */
export function fitTo(
  v: unknown,
  s0: Schema | undefined,
  template: unknown,
  env: Pick<StoreEnv, "schemas" | "ctx">,
  depth = 0,
): unknown {
  const s = resolve(s0, env.schemas);
  if (!s0 || depth > 12) return v;
  if (v === undefined) return template !== undefined ? template : sample(s, env.ctx);
  if (!typeMatches(v, s))
    return template !== undefined && typeMatches(template, s) ? template : sample(s, env.ctx);
  if (Array.isArray(v)) {
    const items = s.items as Schema | undefined;
    const t = Array.isArray(template) ? template[0] : undefined;
    return v.map((x) => fitTo(x, items, t, env, depth + 1));
  }
  if (!isObj(v)) {
    if (Array.isArray(s.enum) && !s.enum.includes(v))
      return s.enum.includes(template) ? template : s.enum[0];
    return v;
  }
  const props = isObj(s.properties) ? (s.properties as Record<string, Schema>) : null;
  const t = isObj(template) ? template : {};
  if (!props) {
    const out: Obj = {};
    for (const [k, x] of Object.entries(v)) if (!k.startsWith("__mock")) out[k] = x;
    return out;
  }
  const required = Array.isArray(s.required) ? (s.required as string[]) : [];
  const out: Obj = {};
  for (const [k, ps] of Object.entries(props)) {
    if (k in v) out[k] = fitTo(v[k], ps, t[k], env, depth + 1);
    else if (k in t) out[k] = t[k];
    else if (required.includes(k)) out[k] = sample(ps, env.ctx, k);
  }
  if (s.additionalProperties !== false)
    for (const [k, x] of Object.entries(v)) if (!(k in out) && !k.startsWith("__mock")) out[k] = x;
  return out;
}
