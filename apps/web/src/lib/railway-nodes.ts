// Railway on the Nodes page (27 §15, #572): Railway services are groups (`group_key`), the service monitor is the
// group's sum row and its replica monitors follow it; Ket's own replicas carry their Erlang node, roles and cluster
// state from `railway_replicas.list` (joined by replica id). Pure helpers, tested in railway-nodes.test.ts.
import type { LiveSeries, LiveSub } from "@/lib/live";
import { LIST_SUBS, type Monitor } from "@/lib/nodes";
import type { Out } from "@/lib/scripts";

export type Replica = NonNullable<Out<"railway_replicas.list">["items"]>[number];

type Ref = Record<string, unknown>;
const ref = (m: Monitor): Ref => (m.platform_ref ?? {}) as Ref;
const str = (v: unknown) => (typeof v === "string" && v !== "" ? v : undefined);

export const isRailway = (m: Monitor) => m.platform === "railway";
export const rwKind = (m: Monitor) => str(ref(m).kind) as "service" | "replica" | undefined;
export const rwService = (m: Monitor) => str(ref(m).service);
export const rwReplicaId = (m: Monitor) => str(ref(m).replica_id);
export const rwRegion = (m: Monitor) => str(ref(m).region);
export const rwStatus = (m: Monitor) => str(ref(m).status);
export const rwDeployment = (m: Monitor) => str(ref(m).deployment_id);
export const rwFirstSeen = (m: Monitor) => {
  const v = ref(m).first_seen_ms;
  return typeof v === "number" ? v : undefined;
};
export const rwNode = (m: Monitor) => str(ref(m).node);
export const rwRoles = (m: Monitor): string[] => {
  const v = ref(m).roles;
  return Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : [];
};

/** Railway regions by id (the four of the docs); an unknown region shows its id. */
const REGIONS: Record<string, string> = {
  "us-west2": "California",
  "us-east4-eqdc4a": "Virginia",
  "europe-west4-drams3a": "Amsterdam",
  "asia-southeast1-eqsg3a": "Singapore",
};
export const regionName = (id: string) => REGIONS[id] ?? id;

/** "RUNNING" → "Running". */
export const statusText = (s: string) =>
  s.charAt(0) + s.slice(1).toLowerCase().replaceAll("_", " ");

export const ALL_ROLES = ["edge", "api", "query", "ai", "scripts", "jobs", "state"];
/** Roles as one short text: "all" for every role. */
export const rolesText = (roles: string[]) =>
  roles.length === 0 ? "" : ALL_ROLES.every((r) => roles.includes(r)) ? "all" : roles.join(", ");

export interface NodeRow {
  m: Monitor;
  /** machine (agent or self-monitor off Railway), a Railway service's sum row, one of its replicas, or the
   * "Show n more" row of a collapsed service (`m` is the group's first monitor) */
  kind: "machine" | "service" | "replica" | "more";
  /** service rows: the replicas listed under it; "more" rows: the replicas folded away */
  replicas?: number;
  /** service rows: the regions its replicas run in, sorted */
  regions?: string[];
  /** the group header the row sits under ("" without Railway rows) */
  group: "" | "machines" | "railway";
}

/** A service with more replicas than this lists only the first ones until it is opened. */
export const REPLICAS_SHOWN = 8;

/**
 * The rows in display order: machines as listed, then each Railway service (by name) with its sum row first and
 * its replicas after it (Ket's own `ket@` replicas first, then by name). A replica whose service row is not in the
 * loaded pages still lists under a group of its own. A service with more than REPLICAS_SHOWN replicas shows the
 * first ones and a "more" row unless its `group_key` is in `open`.
 */
export function nodeRows(monitors: Monitor[], open: ReadonlySet<string> = new Set()): NodeRow[] {
  const machines = monitors.filter((m) => !isRailway(m) || !m.group_key);
  const groups = new Map<string, Monitor[]>();
  for (const m of monitors)
    if (isRailway(m) && m.group_key)
      groups.set(m.group_key, [...(groups.get(m.group_key) ?? []), m]);
  if (groups.size === 0) return machines.map((m) => ({ m, kind: "machine", group: "" }));

  const label = (ms: Monitor[]) =>
    rwService(ms.find((m) => rwKind(m) === "service") ?? ms[0]) ?? ms[0].name ?? "";
  const sorted = [...groups.values()].sort((a, b) => label(a).localeCompare(label(b)));
  const out: NodeRow[] = machines.map((m) => ({ m, kind: "machine", group: "machines" }));
  for (const ms of sorted) {
    const service = ms.find((m) => rwKind(m) === "service");
    const reps = ms
      .filter((m) => m !== service)
      .sort(
        (a, b) =>
          Number(!a.self) - Number(!b.self) ||
          (a.name ?? "").localeCompare(b.name ?? "", undefined, { numeric: true }),
      );
    const regions = [...new Set(reps.map(rwRegion).filter((r): r is string => !!r))].sort();
    if (service)
      out.push({ m: service, kind: "service", replicas: reps.length, regions, group: "railway" });
    const folded = reps.length > REPLICAS_SHOWN && !open.has(ms[0].group_key ?? "");
    for (const m of folded ? reps.slice(0, REPLICAS_SHOWN) : reps)
      out.push({ m, kind: "replica", group: "railway" });
    if (folded)
      out.push({
        m: ms[0],
        kind: "more",
        replicas: reps.length - REPLICAS_SHOWN,
        group: "railway",
      });
  }
  return out;
}

/** The cluster facts of a replica monitor: by its replica id, else by the Erlang node it was adopted with. */
export function replicaOf(m: Monitor, replicas: Replica[] | undefined): Replica | undefined {
  const rid = rwReplicaId(m);
  const node = rwNode(m);
  return replicas?.find(
    (r) => (rid && r.replica_id === rid) || (node && r.node === node) || r.monitor_id === m.id,
  );
}

/** The Railway usage and limit subscriptions added to the list's when Railway rows are shown. */
export const LIST_SUBS_RAILWAY: LiveSub[] = [
  ...LIST_SUBS,
  { id: "rw_cpu", source: "krm", metric: "container.cpu.usage", agg: "avg", by: ["monitor"] },
  { id: "rw_cpu_limit", source: "krm", metric: "railway.cpu.limit", agg: "avg", by: ["monitor"] },
  { id: "rw_mem", source: "krm", metric: "container.memory.usage", agg: "avg", by: ["monitor"] },
  {
    id: "rw_mem_limit",
    source: "krm",
    metric: "railway.memory.limit",
    agg: "avg",
    by: ["monitor"],
  },
];

/** Per monitor: usage ÷ limit at each point (null where either is missing or the limit is 0). */
export function ratioByMonitor(
  usage: LiveSeries[] | undefined,
  limit: LiveSeries[] | undefined,
): Map<string, (number | null)[]> {
  const limits = new Map<string, Map<number, number | null>>();
  for (const s of limit ?? []) {
    const id = s.labels.monitor;
    if (id) limits.set(id, new Map(s.points.map(([ts, v]) => [ts, v])));
  }
  const out = new Map<string, (number | null)[]>();
  for (const s of usage ?? []) {
    const id = s.labels.monitor;
    const lim = id ? limits.get(id) : undefined;
    if (!id || !lim) continue;
    out.set(
      id,
      s.points.map(([ts, v]) => {
        const l = lim.get(ts);
        return v == null || !l ? null : Math.min(1, v / l);
      }),
    );
  }
  return out;
}
