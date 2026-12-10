// API keys (R-19, 01 §4.3-§4.5, #146): the shapes of the keys.* Ops and the grant matrix <-> grant list mapping.
import { type MessageKey, t } from "./i18n";
import type { MeOrg } from "./session";

export type KeyKind = "pk" | "sk" | "vk" | "pat" | "sat" | "mcp" | "agt";
export type Surface = "rest" | "mcp" | "git" | "sdk" | "obs";
export const SURFACES: Surface[] = ["rest", "mcp", "git", "sdk", "obs"];
export const MATCHERS = ["flag", "script", "branch", "insight", "dashboard"] as const;
export type Matcher = (typeof MATCHERS)[number];
export const ROLES = [
  "admin",
  "member",
  "viewer",
  "project_admin",
  "developer",
  "analyst",
  "owner",
] as const;

export interface Grant {
  perm?: string;
  role?: string;
  envs?: string[] | "*";
  projects?: string[] | "*";
  match?: Partial<Record<Matcher, string | string[]>>;
}

export interface ApiKey {
  id: string;
  kind: KeyKind;
  name: string;
  description: string | null;
  org_id: string;
  env_id: string | null;
  member_id: string | null;
  display_prefix: string;
  grants: Grant[] | null;
  scopes: string[];
  ip_allow: string[];
  surfaces: string[];
  family_id: string | null;
  rotated_from: string | null;
  expires_at: string | null;
  last_used_at: string | null;
  last_used_ip: string | null;
  /** 08 §3.2: the newest call of a deprecated Op with this key, and which Op */
  last_deprecated_call_at?: string | null;
  last_deprecated_op?: string | null;
  revoked_at: string | null;
  created_by: string | null;
  created_at: string;
  updated_at: string | null;
  exceeds_creator: boolean;
  /** only in the keys.create / keys.rotate answer */
  token?: string;
}

export interface UsageCount {
  calls: number;
  errors: number;
}
export interface UsageRow extends UsageCount {
  op: string;
  surface: string | null;
  ip: string | null;
  last_at: string;
}
export interface Usage {
  since: string;
  summary: {
    total: UsageCount;
    series: (UsageCount & { hour: string })[];
    ops: (UsageCount & { op: string })[];
  };
  rows: UsageRow[];
  truncated: boolean;
  next: string | null;
}

export interface AuditEntry {
  id: string;
  op: string;
  actor_kind: string;
  actor_id: string;
  on_behalf_of: string | null;
  key_id: string | null;
  via: string | null;
  resource_type: string;
  resource_id: string | null;
  project_id: string | null;
  env_id: string | null;
  changes: Record<string, unknown>;
  request_id: string | null;
  ip: string | null;
  user_agent: string | null;
  at: string;
}

/** One row of the grant matrix: a permission or a role, where it applies, and an optional name pattern. */
export interface GrantRow {
  /** `perm:<permission>` or `role:<role>`; "" until chosen */
  subject: string;
  /** the whole org (every project and environment) */
  all: boolean;
  projects: string[];
  envs: string[];
  matcher: Matcher | "";
  /** comma-separated globs (`*` only) */
  patterns: string;
}

export const emptyRow = (): GrantRow => ({
  subject: "",
  all: false,
  projects: [],
  envs: [],
  matcher: "",
  patterns: "",
});

const subjectOf = (g: Grant) => (g.role ? `role:${g.role}` : `perm:${g.perm ?? ""}`);

function matchOf(row: GrantRow): Grant["match"] | undefined {
  const pats = row.patterns
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean);
  if (!row.matcher || pats.length === 0) return undefined;
  return { [row.matcher]: pats.length === 1 ? pats[0] : pats };
}

/**
 * The grant list of the matrix: one grant per row and scope kind (`projects: "*"` for the whole org, the checked
 * projects, the checked environments outside them). Rows without a subject or a scope are left out.
 */
export function rowsToGrants(rows: GrantRow[], org: MeOrg): Grant[] {
  const out: Grant[] = [];
  for (const row of rows) {
    const [kind, ...rest] = row.subject.split(":");
    const value = rest.join(":");
    if (!value) continue;
    const base: Grant = kind === "role" ? { role: value } : { perm: value };
    const match = matchOf(row);
    if (match) base.match = match;
    if (row.all) {
      out.push({ ...base, projects: "*" });
      continue;
    }
    if (row.projects.length) out.push({ ...base, projects: [...row.projects] });
    const covered = new Set(
      org.projects
        .filter((p) => row.projects.includes(p.id))
        .flatMap((p) => p.environments.map((e) => e.id)),
    );
    const envs = row.envs.filter((e) => !covered.has(e));
    if (envs.length) out.push({ ...base, envs });
  }
  return out;
}

/** The matrix rows of a stored grant list: grants with the same subject and name pattern share a row. */
export function grantsToRows(grants: Grant[] | null | undefined): GrantRow[] {
  const rows = new Map<string, GrantRow>();
  for (const g of grants ?? []) {
    const [matcher, pats] = (Object.entries(g.match ?? {})[0] ?? ["", ""]) as [
      Matcher | "",
      string | string[],
    ];
    const patterns = Array.isArray(pats) ? pats.join(", ") : pats;
    const k = `${subjectOf(g)}|${matcher}|${patterns}`;
    const row = rows.get(k) ?? { ...emptyRow(), subject: subjectOf(g), matcher, patterns };
    if (g.projects === "*" || g.envs === "*") row.all = true;
    else {
      if (Array.isArray(g.projects)) row.projects.push(...g.projects);
      if (Array.isArray(g.envs)) row.envs.push(...g.envs);
    }
    rows.set(k, row);
  }
  return [...rows.values()];
}

/** Short text of one grant for tables: `flags:write on Staging (flag checkout-*)`. */
export function grantLabel(g: Grant, org: MeOrg | undefined): string {
  const who = g.role ? `role ${g.role}` : (g.perm ?? "?");
  const envName = (id: string) => {
    for (const p of org?.projects ?? []) {
      const e = p.environments.find((x) => x.id === id);
      if (e) return `${p.name} · ${e.name}`;
    }
    return id;
  };
  const prjName = (id: string) => org?.projects.find((p) => p.id === id)?.name ?? id;
  const where =
    g.projects === "*" || g.envs === "*"
      ? "everywhere"
      : [
          ...(Array.isArray(g.projects) ? g.projects.map(prjName) : []),
          ...(Array.isArray(g.envs) ? g.envs.map(envName) : []),
        ].join(", ");
  const m = Object.entries(g.match ?? {})
    .map(([k, v]) => `${k} ${Array.isArray(v) ? v.join(", ") : v}`)
    .join("; ");
  return m ? `${who} on ${where} (${m})` : `${who} on ${where}`;
}

export type ExpiryChoice = "30" | "90" | "365" | "never" | "custom";

/** The `expires_at` of an expiry choice (`null` = never); `custom` is a `YYYY-MM-DD` date, end of that day UTC. */
export function expiresAt(choice: ExpiryChoice, custom: string, now = new Date()): string | null {
  if (choice === "never") return null;
  if (choice === "custom") return custom ? new Date(`${custom}T23:59:59Z`).toISOString() : null;
  return new Date(now.getTime() + Number(choice) * 86_400_000).toISOString();
}

/** Lines or commas of an IP allowlist text box, trimmed, blanks dropped. */
export const parseList = (text: string) =>
  text
    .split(/[\n,]/)
    .map((s) => s.trim())
    .filter(Boolean);

export type KeyState = "active" | "expired" | "revoked";

/** Revoked, expired or active (a rotated key stays active until its grace ends). */
export function keyState(k: ApiKey, now = Date.now()): KeyState {
  if (k.revoked_at) return "revoked";
  if (k.expires_at && Date.parse(k.expires_at) <= now) return "expired";
  return "active";
}

const patternsOf = (row: GrantRow) =>
  row.patterns
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean);

/**
 * Why a matrix row cannot be saved, or null. An untouched empty row is fine (left out); a half-filled one is an
 * error, never silently dropped or widened (a permission with no scope, a name kind with no pattern).
 */
export function rowProblem(row: GrantRow): MessageKey | null {
  const scoped = row.all || row.projects.length > 0 || row.envs.length > 0;
  const pats = patternsOf(row).length > 0;
  if (!row.subject) return scoped || row.matcher || pats ? "keys.row_needs_subject" : null;
  if (!scoped) return "keys.row_needs_scope";
  if (row.matcher && !pats) return "keys.row_needs_pattern";
  if (!row.matcher && pats) return "keys.row_needs_matcher";
  return null;
}

/** The first row problem as text (`Row 2: …`), or null when every row can be saved. */
export function matrixProblem(rows: GrantRow[]): string | null {
  for (const [i, row] of rows.entries()) {
    const p = rowProblem(row);
    if (p) return `${t("keys.row_n", { n: i + 1 })}: ${t(p)}`;
  }
  return null;
}

// key order, list order and "a" vs ["a"] do not change what a grant means
const canon = (v: unknown): unknown =>
  Array.isArray(v)
    ? [...v].map(canon).sort((a, b) => (JSON.stringify(a) < JSON.stringify(b) ? -1 : 1))
    : v && typeof v === "object"
      ? Object.fromEntries(
          Object.entries(v)
            .filter(([, x]) => x !== undefined)
            .sort(([a], [b]) => (a < b ? -1 : 1))
            .map(([k, x]) => [
              k,
              typeof x === "string" && k !== "perm" && k !== "role" ? [x] : canon(x),
            ]),
        )
      : v;

/** Whether two grant lists mean the same thing (ignores key order, grant order, single pattern vs list). */
export const sameGrants = (a: Grant[] | null, b: Grant[] | null) =>
  JSON.stringify(canon(a ?? [])) === JSON.stringify(canon(b ?? []));

/** Whether the matrix shows a stored grant list exactly (several matchers in one grant, for example, do not fit). */
export const fitsMatrix = (grants: Grant[] | null, org: MeOrg) =>
  sameGrants(rowsToGrants(grantsToRows(grants), org), grants);
