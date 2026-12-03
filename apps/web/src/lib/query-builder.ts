// The visual query builder's state on the client (15 §7.2): the same JSON `sql.build` / `sql.unbuild` speak
// (`Ket.Query.Builder`), plus what the Builder tab derives from it: the fields a picker offers, the operators a field
// takes, the output names sort and having can name, and the state with half-made rows left out (the server rejects
// them; the builder keeps them on screen while they are being filled in).
import { isNumericType, isTimeType, type SqlSchema } from "@/lib/sql";

export type FieldKind = "text" | "number" | "datetime" | "boolean" | "array" | "id" | "user";

export interface Cond {
  ref?: string;
  op: string;
  value?: unknown;
  type?: string;
  tz?: string;
}
export type Group = { all: Item[] } | { any: Item[] };
export type Item = Cond | Group;

export interface Measure {
  fn: string;
  ref?: string;
  as?: string;
  where?: Group;
}
export interface Join {
  relation: string;
  type?: string;
  as?: string;
  measures?: Measure[];
  within?: { n: number; unit: string };
}
export interface RefColumn {
  ref: string;
  as?: string;
}
export interface FormulaColumn {
  formula: string;
  as: string;
  type?: string;
}
export type Column = RefColumn | FormulaColumn;
export interface Bucket {
  ref: string;
  unit: string;
  tz?: string;
  as?: string;
}
export interface Having {
  ref: string;
  op: string;
  value?: number | number[];
}
export interface Summarize {
  measures?: Measure[];
  group_by?: RefColumn[];
  bucket?: Bucket;
  having?: Having[];
}
export interface SortKey {
  ref: string;
  dir: "asc" | "desc";
}
export interface BuilderState {
  source: string;
  joins?: Join[];
  columns?: Column[];
  filters?: Group;
  summarize?: Summarize;
  sort?: SortKey[];
  limit?: number;
}

/** A join `sql.build` offers on the source (`Ket.Query.Builder.Relations`). */
export interface Relation {
  id: string;
  name: string;
  label: string;
  kind: "sugar" | "aggregated";
  to: string;
  key: string | null;
}

/** What `sql.build` answers. */
export interface Built {
  query: string;
  state: BuilderState;
  sql: string;
  params: Record<string, unknown>;
  referenced_views: string[];
  relations: Relation[];
}

/** What `sql.unbuild` answers. */
export interface Unbuilt {
  fits: boolean;
  state: BuilderState | null;
  reasons: { message: string; line?: number; column?: number; position?: number }[];
}

export interface Field {
  ref: string;
  label: string;
  kind: FieldKind;
  /** the picker group: the source, its properties, a relation */
  group: string;
  type: string;
}

// 15 §7.2 / `Ket.Query.Builder.operators/0`
export const OPERATORS: Record<FieldKind, string[]> = {
  text: [
    "eq",
    "neq",
    "contains",
    "not_contains",
    "starts_with",
    "ends_with",
    "regex",
    "in",
    "nin",
    "is_set",
    "is_not_set",
  ],
  number: ["eq", "neq", "gt", "gte", "lt", "lte", "between", "in", "nin", "is_set", "is_not_set"],
  datetime: [
    "in_last",
    "between",
    "before",
    "after",
    "on",
    "this",
    "in_range",
    "is_set",
    "is_not_set",
  ],
  boolean: ["is_true", "is_false", "is_set", "is_not_set"],
  array: ["has", "has_any", "is_set", "is_not_set"],
  id: ["eq", "neq", "in", "nin", "is_set", "is_not_set"],
  user: ["in_cohort", "not_in_cohort"],
};
export const NO_VALUE = new Set(["is_set", "is_not_set", "is_true", "is_false", "in_range"]);
export const LIST_OPS = new Set(["in", "nin", "has_any"]);
export const MEASURES = [
  "count",
  "uniq",
  "sum",
  "avg",
  "min",
  "max",
  "median",
  "p75",
  "p90",
  "p95",
  "p99",
  "count_if",
] as const;
/** Measures over a number column only. */
export const NUMERIC_MEASURES = new Set(["sum", "avg", "median", "p75", "p90", "p95", "p99"]);
export const UNITS = ["minute", "hour", "day", "week", "month", "year"] as const;
export const THIS_UNITS = ["day", "week", "month", "year"] as const;
export const HAVING_OPS = ["gt", "gte", "lt", "lte", "eq", "neq", "between"] as const;
/** The formula palette (`Ket.Query.Builder.Formula`): every name prints on ClickHouse, DuckDB and Doris. */
export const FORMULA_FNS = [
  "if",
  "coalesce",
  "round",
  "floor",
  "ceil",
  "abs",
  "lower",
  "upper",
  "trim",
  "concat",
  "substring",
  "length",
  "toDate",
  "year",
  "month",
  "day",
  "weekday",
  "hour",
  "dateDiff",
  "extract",
] as const;
export const MAX_DEPTH = 3;
export const LIMIT_MAX = 10_000;
export const PREVIEW_ROWS = 100;
/** `sql.estimate` above this many rows asks before a preview runs (15 §7.5). */
export const HEAVY_ROWS = 1_000_000_000;
/** How long the builder waits after the last change before it builds and previews (tests set 0). */
export const builderTiming = { debounceMs: 400 };

// the views whose rows carry JSON `properties` (`Ket.Query.KetQL.caps/1` :props)
const PROPS_VIEWS = new Set(["events", "events_all", "crashes", "feedback", "ai_requests"]);

export const isGroup = (x: Item): x is Group => "all" in x || "any" in x;
export const groupKind = (g: Group): "all" | "any" => ("any" in g ? "any" : "all");
export const groupItems = (g: Group): Item[] => ("any" in g ? g.any : g.all);
export const makeGroup = (kind: "all" | "any", items: Item[]): Group =>
  kind === "any" ? { any: items } : { all: items };
export const isFormula = (c: Column): c is FormulaColumn => "formula" in c;

/** The column kind of a typed column (ClickHouse or the backend's type names). */
export function columnKind(name: string, type: string): FieldKind {
  if (/^(Nullable\()?Array|\[\]$|^LIST/i.test(type)) return "array";
  if (/Bool/i.test(type)) return "boolean";
  if (isTimeType(type) || /^(TIMESTAMP|DATE)/i.test(type)) return "datetime";
  if (isNumericType(type) || /^(BIGINT|INTEGER|DOUBLE|DECIMAL|HUGEINT|UBIGINT)/i.test(type))
    return "number";
  if (/(^|_)id$/.test(name)) return "id";
  return "text";
}

/** A property's kind from its sampled type ("Int64", "Float64", "Bool", "DateTime64", "String"). */
export function propKind(type: string): FieldKind {
  if (/bool/i.test(type)) return "boolean";
  if (/date|time/i.test(type)) return "datetime";
  if (/int|float|num|decimal/i.test(type)) return "number";
  if (/array/i.test(type)) return "array";
  return "text";
}

/** The label a ref reads as on a chip: the source and `properties.` drop out ("plan", "user.country"). */
export function refLabel(ref: string | undefined, source: string): string {
  if (!ref) return "";
  if (ref === "user") return "user";
  const own = ref.startsWith(`${source}.`) ? ref.slice(source.length + 1) : ref;
  return own.replace(/^properties\./, "").replace(/^(user|groups\.\w+)\.properties\./, "$1.");
}

/** The KetQL path a formula reads a field by (`properties.plan`, `user.properties.country`). */
export const formulaPath = (ref: string, source: string): string =>
  ref.startsWith(`${source}.`) ? ref.slice(source.length + 1) : ref;

/** The relations the state reads: listed in `joins`, or (after `sql.unbuild`) named by a ref. */
function sugarUsed(state: BuilderState, name: string): boolean {
  if (state.joins?.some((j) => j.relation.endsWith(`.${name}`))) return true;
  return JSON.stringify(state).includes(`"${name}.`);
}

/** The alias an aggregated join's columns are read by. */
export const joinAlias = (j: Join, rel: Pick<Relation, "name">) => j.as ?? `their_${rel.name}`;

/** The default base of an output name (`Ket.Query.Builder.base/2`): a ref's last segment without a leading `$`. */
export const baseName = (ref: string): string => (ref.split(".").pop() ?? ref).replace(/^\$/, "");

function unique(names: string[]): string[] {
  const taken = new Set<string>();
  return names.map((base) => {
    let n = base;
    for (let i = 2; taken.has(n); i++) n = `${base}_${i}`;
    taken.add(n);
    return n;
  });
}

/** Output names of measures, as the server names them (`count`, `count_if`, `<fn>_<column>`, repeats `_2`). */
export function measureNames(measures: Measure[]): string[] {
  const named = measures.map((m) => m.as);
  const bases = unique(
    measures.map((m) =>
      m.as
        ? m.as
        : m.fn === "count" || m.fn === "count_if"
          ? m.fn
          : `${m.fn}_${baseName(m.ref ?? "")}`,
    ),
  );
  return bases.map((b, i) => named[i] ?? b);
}

/** The select list's names of a summarized state: bucket, group keys, measures. */
export function outputNames(s: Summarize | undefined): { name: string; measure: boolean }[] {
  if (!s) return [];
  const slots: { base: string; as?: string; measure: boolean }[] = [
    ...(s.bucket ? [{ base: s.bucket.unit, as: s.bucket.as, measure: false }] : []),
    ...(s.group_by ?? []).map((g) => ({ base: baseName(g.ref), as: g.as, measure: false })),
    ...(s.measures ?? []).map((m) => ({
      base: m.fn === "count" || m.fn === "count_if" ? m.fn : `${m.fn}_${baseName(m.ref ?? "")}`,
      as: m.as,
      measure: true,
    })),
  ];
  const names = unique(slots.map((x) => x.as ?? x.base));
  return slots.map((x, i) => ({ name: x.as ?? names[i], measure: x.measure }));
}

/** Every field the pickers offer for the state: the source's columns and properties, then each relation's. */
export function fieldsOf(
  state: BuilderState,
  schema: SqlSchema | undefined,
  relations: Relation[],
  labels: { properties: string; userProperties: string; user: string },
): Field[] {
  const { source } = state;
  const view = schema?.views.find((v) => v.name === source);
  const out: Field[] = [];
  for (const c of view?.columns ?? [])
    if (c.name !== "properties")
      out.push({
        ref: `${source}.${c.name}`,
        label: c.name,
        kind: columnKind(c.name, c.type),
        group: source,
        type: c.type,
      });
  const props = schema?.properties ?? [];
  if (PROPS_VIEWS.has(source))
    for (const p of props)
      if (p.scope === "event")
        out.push({
          ref: `${source}.properties.${p.key}`,
          label: p.key,
          kind: propKind(p.type),
          group: labels.properties,
          type: p.type,
        });
  const userRel = relations.find((r) => r.kind === "sugar" && r.name === "user");
  if (userRel) {
    out.push({ ref: "user", label: labels.user, kind: "user", group: source, type: "" });
    if (sugarUsed(state, "user"))
      for (const p of props)
        if (p.scope === "user")
          out.push({
            ref: `user.properties.${p.key}`,
            label: `user.${p.key}`,
            kind: propKind(p.type),
            group: labels.userProperties,
            type: p.type,
          });
  }
  const sessionRel = relations.find((r) => r.kind === "sugar" && r.name === "session");
  if (sessionRel && sugarUsed(state, "session"))
    for (const c of schema?.views.find((v) => v.name === "sessions")?.columns ?? [])
      out.push({
        ref: `session.${c.name}`,
        label: `session.${c.name}`,
        kind: columnKind(c.name, c.type),
        group: sessionRel.label,
        type: c.type,
      });
  for (const j of state.joins ?? []) {
    const rel = relations.find((r) => r.id === j.relation);
    if (rel?.kind !== "aggregated") continue;
    const alias = joinAlias(j, rel);
    for (const n of measureNames(j.measures ?? [{ fn: "count" }]))
      out.push({
        ref: `${alias}.${n}`,
        label: `${alias}.${n}`,
        kind: "number",
        group: rel.label,
        type: "Float64",
      });
  }
  return out;
}

/** The fields of another view (an aggregated join's measures read the joined view). */
export function viewFields(view: string, schema: SqlSchema | undefined): Field[] {
  return (schema?.views.find((v) => v.name === view)?.columns ?? [])
    .filter((c) => c.name !== "properties")
    .map((c) => ({
      ref: `${view}.${c.name}`,
      label: c.name,
      kind: columnKind(c.name, c.type),
      group: view,
      type: c.type,
    }));
}

/** The kind of a ref among `fields` (unknown refs, e.g. a group property read back from SQL, are text). */
export const kindOf = (ref: string | undefined, fields: Field[]): FieldKind =>
  ref === "user" ? "user" : (fields.find((f) => f.ref === ref)?.kind ?? "text");

/** The source's time column the default bucket and "last 7 days" use. */
export function timeField(source: string, schema: SqlSchema | undefined): string | null {
  const cols = schema?.views.find((v) => v.name === source)?.columns ?? [];
  const ts = cols.find((c) => c.name === "timestamp") ?? cols.find((c) => isTimeType(c.type));
  return ts ? `${source}.${ts.name}` : null;
}

/**
 * The opinionated start (15 §7.2): a "last 7 days" filter and a count per day, sorted by day, 100 rows; a view
 * without a time column starts as its first 100 rows.
 */
export function defaultState(source = "events", schema?: SqlSchema): BuilderState {
  const ts = schema ? timeField(source, schema) : source === "events" ? "events.timestamp" : null;
  if (!ts) return { source, limit: PREVIEW_ROWS };
  return {
    source,
    filters: { all: [{ ref: ts, op: "in_last", value: { n: 7, unit: "day" } }] },
    summarize: { measures: [{ fn: "count" }], bucket: { ref: ts, unit: "day" } },
    sort: [{ ref: "day", dir: "asc" }],
    limit: PREVIEW_ROWS,
  };
}

const filled = (v: unknown): boolean =>
  v !== undefined &&
  v !== null &&
  v !== "" &&
  !(typeof v === "number" && Number.isNaN(v)) &&
  !(Array.isArray(v) && (v.length === 0 || !v.every(filled)));

/** A condition with everything its operator needs. */
export function condReady(c: Cond): boolean {
  if (c.op === "dashboard_filters") return true;
  if (!c.ref || !c.op) return false;
  if (NO_VALUE.has(c.op)) return true;
  if (c.op === "in_last") {
    const v = c.value as { n?: unknown; unit?: unknown } | undefined;
    return typeof v?.n === "number" && v.n >= 1 && typeof v.unit === "string";
  }
  if (c.op === "between") return Array.isArray(c.value) && c.value.length === 2 && filled(c.value);
  return filled(c.value);
}

function readyGroup(g: Group): Group | undefined {
  const items = groupItems(g).flatMap((x): Item[] => {
    if (isGroup(x)) {
      const sub = readyGroup(x);
      return sub ? [sub] : [];
    }
    return condReady(x) ? [x] : [];
  });
  return items.length ? makeGroup(groupKind(g), items) : undefined;
}

const measureReady = (m: Measure): boolean =>
  m.fn === "count" ? true : m.fn === "count_if" ? !!(m.where && readyGroup(m.where)) : !!m.ref;

/**
 * The state as `sql.build` takes it: half-made rows (no field yet, a value still empty) are left out, and so are
 * sort keys and having rows that name an output that is gone.
 */
export function readyState(s: BuilderState): BuilderState {
  const out: BuilderState = { source: s.source };
  if (s.joins?.length) out.joins = s.joins;
  const columns = (s.columns ?? []).filter((c) =>
    isFormula(c) ? c.formula.trim() !== "" && !!c.as : !!c.ref,
  );
  if (columns.length) out.columns = columns;
  const filters = s.filters && readyGroup(s.filters);
  if (filters) out.filters = filters;
  if (s.summarize) {
    const measures = (s.summarize.measures ?? [])
      .filter(measureReady)
      .map((m) => (m.fn === "count_if" && m.where ? { ...m, where: readyGroup(m.where) } : m));
    const group_by = (s.summarize.group_by ?? []).filter((g) => !!g.ref);
    const bucket = s.summarize.bucket?.ref ? s.summarize.bucket : undefined;
    const sum: Summarize = {
      ...(measures.length ? { measures } : {}),
      ...(group_by.length ? { group_by } : {}),
      ...(bucket ? { bucket } : {}),
    };
    const names = new Set(
      outputNames(sum)
        .filter((o) => o.measure)
        .map((o) => o.name),
    );
    const having = (s.summarize.having ?? []).filter(
      (h) =>
        names.has(h.ref) &&
        (h.op === "between"
          ? Array.isArray(h.value) && h.value.length === 2 && filled(h.value)
          : typeof h.value === "number" && !Number.isNaN(h.value)),
    );
    if (having.length) sum.having = having;
    if (Object.keys(sum).length) out.summarize = sum;
  }
  const outputs = new Set(outputNames(out.summarize).map((o) => o.name));
  const sort = (s.sort ?? []).filter(
    (k) => !!k.ref && (k.ref.includes(".") ? !out.summarize : outputs.has(k.ref) || !out.summarize),
  );
  if (sort.length) out.sort = sort;
  if (s.limit) out.limit = Math.min(Math.max(1, Math.trunc(s.limit)), LIMIT_MAX);
  return out;
}

/** The preview of a built query: its own `LIMIT` capped at 100 rows (canonical KetQL ends with `LIMIT n`). */
export function previewQuery(query: string, cap = PREVIEW_ROWS): string {
  const m = /\nLIMIT (\d+)\s*$/.exec(query);
  if (m) return Number(m[1]) <= cap ? query : `${query.slice(0, m.index)}\nLIMIT ${cap}`;
  return `${query.replace(/\s+$/, "")}\nLIMIT ${cap}`;
}

/** Variables a built query reads with none set on the page: the last 7 days, no dashboard filters. */
export function stubVariables(query: string, today = new Date()): Record<string, unknown> {
  const day = (d: Date) => d.toISOString().slice(0, 10);
  const out: Record<string, unknown> = {};
  if (query.includes("{date_from}"))
    out.date_from = day(new Date(today.getTime() - 7 * 86_400_000));
  if (query.includes("{date_to}")) out.date_to = day(today);
  return out;
}

// ---- edits by path: a path is the list of item indexes from the top filter group ----

export function itemAt(g: Group, path: number[]): Item | undefined {
  let cur: Item = g;
  for (const i of path) {
    if (!isGroup(cur)) return undefined;
    cur = groupItems(cur)[i];
    if (!cur) return undefined;
  }
  return cur;
}

/** `g` with the item at `path` replaced by `f(item)`; `f` returning null removes it. */
export function updateAt(g: Group, path: number[], f: (x: Item) => Item | null): Group {
  if (path.length === 0) {
    const r = f(g);
    return r && isGroup(r) ? r : makeGroup(groupKind(g), []);
  }
  const [i, ...rest] = path;
  const items = groupItems(g);
  const next = items.flatMap((x, j): Item[] => {
    if (j !== i) return [x];
    if (rest.length === 0) {
      const r = f(x);
      return r ? [r] : [];
    }
    return isGroup(x) ? [updateAt(x, rest, f)] : [x];
  });
  return makeGroup(groupKind(g), next);
}

/** `g` with `item` appended to the group at `path`. */
export const appendAt = (g: Group, path: number[], item: Item): Group =>
  updateAt(g, path, (x) => (isGroup(x) ? makeGroup(groupKind(x), [...groupItems(x), item]) : x));
