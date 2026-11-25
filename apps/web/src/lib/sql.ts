// SQL editor helpers (02 §10.7, §10.9): the Op shapes the editor reads and the pure bits the page and tests share.

/** The analytics backends' raw SQL dialects (11 §3.4); the editor offers KetQL plus the active one only. */
export type RawDialect = "clickhouse" | "duckdb" | "doris";
export type Dialect = "ketql" | RawDialect;

export const RAW_DIALECTS: readonly RawDialect[] = ["clickhouse", "duckdb", "doris"];

export const DIALECT_LABEL: Record<Dialect, string> = {
  ketql: "KetQL",
  clickhouse: "ClickHouse",
  duckdb: "DuckDB",
  doris: "Doris",
};

const isRaw = (d: unknown): d is RawDialect => RAW_DIALECTS.includes(d as RawDialect);

/** The active backend's raw dialect (`sql.schema` → `dialect`); older servers send none: ClickHouse. */
export const activeDialect = (s: { dialect?: unknown } | undefined): RawDialect =>
  isRaw(s?.dialect) ? s.dialect : "clickhouse";

/** A dialect read from storage or the server: a known raw name, else KetQL. */
export const asDialect = (d: unknown): Dialect => (isRaw(d) ? d : "ketql");

// shortcut: sql.query/sql.translate/insights accept only `ketql | clickhouse` (schemas.ex enum); add duckdb/doris
// here when #194/#197 widen those enums
export const SERVER_RAW: readonly RawDialect[] = ["clickhouse"];

/** Whether the server can run the active backend's raw SQL yet (the toggle disables the raw segment otherwise). */
export const rawRunnable = (active: RawDialect): boolean => SERVER_RAW.includes(active);

/** What the editor runs a stored dialect as: the active raw dialect when runnable, else KetQL. */
export const editorDialect = (d: unknown, active: RawDialect): Dialect =>
  d === active && rawRunnable(active) ? active : "ketql";

/** Monaco's built-in language closest to each backend (DuckDB speaks PostgreSQL, Doris the MySQL protocol). */
export const monacoLanguage = (d: Dialect, active: RawDialect): string =>
  ({ clickhouse: "sql", duckdb: "pgsql", doris: "mysql" })[d === "ketql" ? active : d];

const COMMON_KEYWORDS = [
  "SELECT",
  "FROM",
  "WHERE",
  "GROUP BY",
  "ORDER BY",
  "HAVING",
  "LIMIT",
  "OFFSET",
  "WITH",
  "AS",
  "DISTINCT",
  "JOIN",
  "LEFT JOIN",
  "INNER JOIN",
  "ON",
  "USING",
  "UNION ALL",
  "AND",
  "OR",
  "NOT",
  "IN",
  "BETWEEN",
  "LIKE",
  "IS NULL",
  "IS NOT NULL",
  "CASE",
  "WHEN",
  "THEN",
  "ELSE",
  "END",
  "INTERVAL",
  "DESC",
  "ASC",
  "WITH ROLLUP",
];
const COMMON_FUNCTIONS = [
  "count",
  "sum",
  "avg",
  "min",
  "max",
  "coalesce",
  "round",
  "lower",
  "upper",
  "length",
  "concat",
  "now",
];
const WORDS: Record<RawDialect, { keywords: string[]; functions: string[] }> = {
  clickhouse: {
    keywords: ["PREWHERE", "QUALIFY", "ILIKE", "ARRAY JOIN", "FINAL", "WITH TOTALS", "WITH FILL"],
    functions: [
      "countIf",
      "uniq",
      "uniqExact",
      "uniqIf",
      "sumIf",
      "quantile",
      "median",
      "any",
      "argMax",
      "argMin",
      "groupArray",
      "toStartOfMinute",
      "toStartOfHour",
      "toStartOfDay",
      "toStartOfWeek",
      "toStartOfMonth",
      "toStartOfInterval",
      "toDate",
      "toDateTime",
      "today",
      "dateDiff",
      "if",
      "multiIf",
      "splitByChar",
      "arrayJoin",
      "has",
    ],
  },
  duckdb: {
    keywords: ["QUALIFY", "ILIKE", "FILTER", "EXCLUDE", "UNNEST", "PIVOT", "USING SAMPLE"],
    functions: [
      "count_if",
      "approx_count_distinct",
      "quantile_cont",
      "median",
      "any_value",
      "arg_max",
      "arg_min",
      "list",
      "date_trunc",
      "time_bucket",
      "date_diff",
      "strftime",
      "current_date",
      "json_extract_string",
      "regexp_matches",
      "list_contains",
      "unnest",
    ],
  },
  doris: {
    keywords: ["LATERAL VIEW", "QUALIFY"],
    functions: [
      "count_if",
      "approx_count_distinct",
      "percentile_approx",
      "any_value",
      "max_by",
      "min_by",
      "collect_list",
      "explode",
      "date_trunc",
      "datediff",
      "date_format",
      "curdate",
      "ifnull",
      "get_json_string",
      "regexp",
      "array_contains",
      "window_funnel",
      "if",
    ],
  },
};

/** Completion words of a dialect: KetQL is the active backend's SQL plus `inCohort` and the dashboard variables. */
export function completionWords(d: Dialect, active: RawDialect) {
  const raw = d === "ketql" ? active : d;
  const ketql = d === "ketql";
  return {
    keywords: [...COMMON_KEYWORDS, ...WORDS[raw].keywords],
    functions: [...COMMON_FUNCTIONS, ...WORDS[raw].functions, ...(ketql ? ["inCohort"] : [])],
    variables: ketql ? ["date_from", "date_to", "interval", "filters"] : [],
  };
}

export interface SqlColumn {
  name: string;
  type: string;
}

export interface SqlResult {
  columns: SqlColumn[];
  rows: unknown[][];
  sql: string;
  meta: {
    query_id?: string;
    query_ms?: number;
    rows_read?: number;
    bytes_read?: number;
    row_limit?: number;
    truncated?: boolean;
    cached?: boolean;
  };
}

export interface QueryHandle {
  query_id: string;
  status: "running" | "done" | "failed" | "cancelled";
  progress?: {
    elapsed_ms?: number;
    read_rows?: number;
    total_rows_approx?: number;
    fraction?: number;
  };
  result?: SqlResult;
  error?: { code?: string; message?: string; details?: Record<string, unknown> };
}

export interface SqlSchema {
  views: { name: string; columns: SqlColumn[] }[];
  properties: { scope: "event" | "user"; key: string; type: string }[];
  group_types?: { name: string; index: number }[];
  cohorts?: { id: string; name: string }[];
  /** the active backend's raw dialect; column types use its type names */
  dialect?: RawDialect;
}

export interface HistoryRun {
  id: string;
  query: string;
  dialect: Dialect;
  status: "ok" | "error";
  error_code: string | null;
  duration_ms: number | null;
  rows: number | null;
  ran_at: string;
}

export interface Viz {
  type: "table" | "line" | "bar";
  x?: string;
  y?: string[];
}

export interface SqlInsightQuery {
  kind: "sql";
  dialect: Dialect;
  query: string;
  params?: Record<string, { type: string; default?: string }>;
  viz?: Viz;
  transform?: { name: string };
}

export interface Insight {
  id: string;
  project_id: string;
  name: string;
  description: string | null;
  query: SqlInsightQuery | Record<string, unknown>;
  view_name: string | null;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface Variables {
  date_from?: string;
  date_to?: string;
  interval?: string;
}

export const isSqlInsight = (i: Insight): i is Insight & { query: SqlInsightQuery } =>
  (i.query as { kind?: unknown }).kind === "sql";

/** A saved raw SQL insight written for another backend (after `ket migrate`): it must be rewritten (11 §3.4). */
export const needsRewrite = (i: Insight, active: RawDialect): boolean =>
  isSqlInsight(i) && isRaw(i.query.dialect) && i.query.dialect !== active;

/** The `{name:Type}` parameters of a query, in first-seen order (KetQL variables like `{date_from}` are untyped). */
export function queryParams(query: string): { name: string; type: string }[] {
  const seen = new Map<string, string>();
  for (const m of query.matchAll(/\{([A-Za-z_]\w*):([^{}]+)\}/g))
    if (!seen.has(m[1])) seen.set(m[1], m[2].trim());
  return [...seen].map(([name, type]) => ({ name, type }));
}

/** The KetQL dashboard variables a query uses (`{date_from}`, `{date_to}`, `{interval}`, `{filters}`). */
export function queryVariables(query: string): string[] {
  return ["date_from", "date_to", "interval", "filters"].filter((v) => query.includes(`{${v}}`));
}

/** The sql.* Op input for the editor state; empty variables and params are left out. */
export function sqlInput(
  envId: string,
  s: { query: string; dialect: Dialect; params: Record<string, string>; variables: Variables },
): Record<string, unknown> {
  const params = Object.fromEntries(
    queryParams(s.query)
      .filter((p) => s.params[p.name] !== undefined && s.params[p.name] !== "")
      .map((p) => [p.name, s.params[p.name]]),
  );
  const variables = Object.fromEntries(Object.entries(s.variables).filter(([, v]) => v));
  return {
    env_id: envId,
    query: s.query,
    dialect: s.dialect,
    ...(Object.keys(params).length ? { params } : {}),
    ...(Object.keys(variables).length ? { variables } : {}),
  };
}

/** A cell as text: JSON for arrays/objects, empty for null. */
export function cellText(v: unknown): string {
  if (v === null || v === undefined) return "";
  return typeof v === "object" ? JSON.stringify(v) : String(v);
}

const NUMERIC = /^(Nullable\()?(U?Int\d+|Float\d+|Decimal)/;
const TIME = /^(Nullable\()?(Date|DateTime)/;
export const isNumericType = (type: string) => NUMERIC.test(type);
export const isTimeType = (type: string) => TIME.test(type);

/** A chart default for a result: first time/any column as x, its numeric columns as y; null when nothing plots. */
export function defaultViz(columns: SqlColumn[]): Viz | null {
  const ys = columns.filter((c) => isNumericType(c.type)).map((c) => c.name);
  const x = columns.find((c) => isTimeType(c.type)) ?? columns.find((c) => !ys.includes(c.name));
  const y = ys.filter((n) => n !== x?.name);
  if (!x || y.length === 0) return null;
  return { type: isTimeType(x.type) ? "line" : "bar", x: x.name, y };
}

/** Columnar series for a chart: x as epoch seconds for a time column (rows sorted by it, unparseable ones
 * dropped: uPlot needs ascending x), else the row index with `labels` as tick text; y as numbers. */
export function chartData(
  result: SqlResult,
  viz: Viz,
): { xs: number[]; labels: string[]; ys: (number | null)[][]; time: boolean } {
  const xi = result.columns.findIndex((c) => c.name === viz.x);
  const time = xi >= 0 && isTimeType(result.columns[xi].type);
  let rows = result.rows;
  let xs: number[];
  if (time) {
    const keyed = rows
      .map((r) => ({ r, x: epochMs(String(r[xi])) / 1000 }))
      .filter((k) => !Number.isNaN(k.x))
      .sort((a, b) => a.x - b.x);
    rows = keyed.map((k) => k.r);
    xs = keyed.map((k) => k.x);
  } else xs = rows.map((_, i) => i);
  const labels = rows.map((r) => cellText(xi >= 0 ? r[xi] : ""));
  const ys = (viz.y ?? []).map((name) => {
    const yi = result.columns.findIndex((c) => c.name === name);
    return rows.map((r) => {
      const n = Number(r[yi]);
      return yi < 0 || r[yi] === null || Number.isNaN(n) ? null : n;
    });
  });
  return { xs, labels, ys, time };
}

/** A ClickHouse Date/DateTime JSON value (`2026-03-01`, `2026-03-01 10:00:00.000`, UTC unless zoned) as epoch ms. */
export function epochMs(v: string): number {
  let s = v.trim().replace(" ", "T");
  if (/^\d{4}-\d\d-\d\d$/.test(s)) s += "T00:00:00";
  if (!/(Z|[+-]\d\d:?\d\d)$/.test(s)) s += "Z";
  return Date.parse(s);
}

/** Saves `content` as a file through a temporary object URL (sql.download returns the body inline). */
export function saveFile(content: string, type: string, filename: string) {
  const url = URL.createObjectURL(new Blob([content], { type }));
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.click();
  URL.revokeObjectURL(url);
}
