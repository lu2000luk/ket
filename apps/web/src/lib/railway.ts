// Instance settings → Railway (27 §24, #575): pure helpers for the connect dialog, the Scale layout editor and its
// progress, the region-role editor and the autoscale rule form. Tested in railway.test.ts.
import type { Out } from "@/lib/scripts";
import { regionName } from "./railway-nodes";

export type Status = Out<"railway.status">;
export type Connection = NonNullable<Status["connection"]>;
export type Check = Out<"railway.token_check">;
export type ScaleView = Out<"railway_scale.get">;
export type Preview = Out<"railway_scale.preview">;
export type Change = NonNullable<Out<"railway_scale.changes">["items"]>[number];
export type Service = NonNullable<Out<"railway_services.list">["services"]>[number];
export type Rule = Out<"railway_autoscale.get">;
export type Layout = Record<string, number>;

/** The probes of `railway.token_check`, in the order the dialog lists them. */
export const CAN_KEYS = [
  "metrics",
  "http_logs",
  "traces",
  "deployments",
  "scale",
  "usage",
] as const;

/** At most 64 replicas in one cluster (27 §23): the stepper never goes past it. */
export const CLUSTER_MAX = 64;

/** A layout without zero or negative regions (what the Ops compare). */
export function cleanLayout(l: Layout): Layout {
  return Object.fromEntries(Object.entries(l).filter(([, n]) => Number.isFinite(n) && n > 0));
}

export const layoutTotal = (l: Layout) => Object.values(cleanLayout(l)).reduce((a, n) => a + n, 0);

export function sameLayout(a: Layout, b: Layout): boolean {
  const x = cleanLayout(a);
  const y = cleanLayout(b);
  const keys = new Set([...Object.keys(x), ...Object.keys(y)]);
  return [...keys].every((k) => (x[k] ?? 0) === (y[k] ?? 0));
}

/** One region's replicas set to `n`, clamped to 0..CLUSTER_MAX (0 drops the region). */
export function setRegion(l: Layout, region: string, n: number): Layout {
  const v = Math.max(0, Math.min(CLUSTER_MAX, Math.round(Number.isFinite(n) ? n : 0)));
  return { ...l, [region]: v };
}

/** "Amsterdam 2 · California 1" (largest first, then by name); "—" for an empty layout. */
export function layoutText(l: Layout | null | undefined): string {
  const e = Object.entries(cleanLayout(l ?? {}));
  if (e.length === 0) return "—";
  return e
    .sort((a, b) => b[1] - a[1] || regionName(a[0]).localeCompare(regionName(b[0])))
    .map(([r, n]) => `${regionName(r)} ${n}`)
    .join(" · ");
}

/**
 * The rows of the layout editor: every region Railway offers, plus any region in the layout or running replicas
 * that the list lacks (an old or unknown one); regions in use first, then by name.
 */
export function editorRegions(
  view: Pick<ScaleView, "regions" | "layout" | "running">,
  draft: Layout,
): { name: string; location: string | null }[] {
  const known = new Map((view.regions ?? []).map((r) => [r.name ?? "", r.location ?? null]));
  for (const r of [
    ...Object.keys(view.layout ?? {}),
    ...Object.keys(view.running ?? {}),
    ...Object.keys(draft),
  ])
    if (r && !known.has(r)) known.set(r, null);
  known.delete("");
  const used = (r: string) => (view.layout?.[r] ?? 0) + (draft[r] ?? 0) > 0;
  return [...known.entries()]
    .map(([name, location]) => ({ name, location }))
    .sort(
      (a, b) =>
        Number(used(b.name)) - Number(used(a.name)) ||
        regionName(a.name).localeCompare(regionName(b.name)),
    );
}

export type Step = "send" | "deploy" | "join" | "done";
export const STEPS: Step[] = ["send", "deploy", "join", "done"];

const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
const sumOf = (v: unknown) =>
  v && typeof v === "object"
    ? Object.values(v as Record<string, unknown>).reduce<number>((a, n) => a + num(n), 0)
    : 0;

/**
 * Where a scale change stands (27 §14.1): `current` is the step in progress (`done` once finished), `failed` when it
 * ended badly; `running` and `clustered` count the new deployment's replicas against `target` from the last watch.
 * A change of another service (`own` false) has no cluster step: `clustered` is null.
 */
export function progress(
  c: Pick<Change, "state" | "after" | "status">,
  own = true,
): {
  current: Step;
  failed: boolean;
  running: number;
  clustered: number | null;
  target: number;
} {
  const s = (c.status ?? {}) as Record<string, unknown>;
  const target = layoutTotal((c.after ?? {}) as Layout);
  const running = sumOf(s.running);
  const clustered = own ? sumOf(s.clustered) : null;
  const failed = c.state === "failed";
  const finished = c.state === "done" || c.state === "rolled_back";
  let current: Step;
  if (finished) current = "done";
  else if (c.state === "pending" || c.state === "applying") current = "send";
  else if (running < target) current = "deploy";
  else current = clustered === null ? "deploy" : "join";
  return { current, failed, running, clustered, target };
}

/** The open states of a scale change: the Scale tab polls while one is in flight. */
export const OPEN_STATES = new Set(["pending", "applying", "waiting"]);

/** `KET_ROLES` text for a set of roles: empty (or every role) is `all`. */
export function rolesValue(roles: string[], all: readonly string[]): string {
  const set = all.filter((r) => roles.includes(r));
  return set.length === 0 || set.length === all.length ? "all" : set.join(",");
}

/** The roles a `KET_ROLES` text names (`all` → every role). */
export function rolesOf(value: string | null | undefined, all: readonly string[]): string[] {
  if (!value || value.trim() === "all") return [...all];
  return value
    .split(",")
    .map((s) => s.trim())
    .filter((r) => all.includes(r));
}

/**
 * The `region_roles` patch from the stored mapping to the edited one: changed regions with their value, removed
 * ones (or ones set back to `all`) as null. Empty when nothing changed.
 */
export function rolesPatch(
  stored: Record<string, string>,
  edited: Record<string, string>,
): Record<string, string | null> {
  const out: Record<string, string | null> = {};
  for (const [r, v] of Object.entries(edited)) {
    const next = v === "all" ? null : v;
    if ((stored[r] ?? null) !== next) out[r] = next;
  }
  for (const r of Object.keys(stored)) if (!(r in edited)) out[r] = null;
  return out;
}

/** "$1,234.50" (two decimals under 1 000, none above); "—" without a value. */
export function usd(n: number | null | undefined): string {
  if (n === null || n === undefined || !Number.isFinite(n)) return "—";
  return new Intl.NumberFormat("en-US", {
    style: "currency",
    currency: "USD",
    maximumFractionDigits: Math.abs(n) >= 1000 ? 0 : 2,
    minimumFractionDigits: Math.abs(n) >= 1000 ? 0 : 2,
  }).format(n);
}

/** A signed cost change: "+$12.40" / "−$3.00". */
export function usdDelta(n: number | null | undefined): string {
  if (n === null || n === undefined || !Number.isFinite(n)) return "—";
  const s = usd(Math.abs(n));
  return n > 0 ? `+${s}` : n < 0 ? `−${s}` : s;
}

export const DAYS = [1, 2, 3, 4, 5, 6, 7] as const;

export interface WindowDraft {
  days: number[];
  from: string;
  to: string;
  replicas: number;
}

const HHMM = /^([01]\d|2[0-3]):[0-5]\d$/;

/** The schedule windows a rule form sends; null when a window is incomplete (the form shows the error). */
export function windowsInput(ws: WindowDraft[]): WindowDraft[] | null {
  for (const w of ws)
    if (!HHMM.test(w.from) || !HHMM.test(w.to) || !Number.isInteger(w.replicas) || w.replicas < 1)
      return null;
  return ws.map((w) => ({ ...w, days: [...w.days].sort((a, b) => a - b) }));
}

/** "Mon–Fri", "Sat, Sun", "Every day" style text for a window's days (1 = Monday). */
export function daysText(days: number[] | null | undefined, names: readonly string[]): string {
  const d = [...new Set(days ?? [])].filter((x) => x >= 1 && x <= 7).sort((a, b) => a - b);
  if (d.length === 0 || d.length === 7) return names[7] ?? "";
  const runs: number[][] = [];
  for (const x of d) {
    const last = runs.at(-1);
    if (last && last[last.length - 1] === x - 1) last.push(x);
    else runs.push([x]);
  }
  return runs
    .map((r) =>
      r.length >= 3
        ? `${names[r[0] - 1]}–${names[r[r.length - 1] - 1]}`
        : r.map((x) => names[x - 1]).join(", "),
    )
    .join(", ");
}
