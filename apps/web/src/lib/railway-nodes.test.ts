// Railway on the Nodes page (#572): row order and groups, the cluster join, usage ÷ limit, labels; and the remote
// node of a request span.
import { describe, expect, it } from "vitest";
import type { Monitor } from "@/lib/nodes";
import {
  nodeRows,
  REPLICAS_SHOWN,
  type Replica,
  ratioByMonitor,
  regionName,
  replicaOf,
  rolesText,
  statusText,
} from "@/lib/railway-nodes";
import { remoteNode } from "@/lib/requests";

const mon = (id: string, name: string, extra: Partial<Monitor> = {}) =>
  ({ id, name, state: "online", ...extra }) as Monitor;
const rw = (id: string, name: string, ref: Record<string, unknown>, extra: Partial<Monitor> = {}) =>
  mon(id, name, {
    platform: "railway",
    group_key: `railway:${ref.service_id ?? "s1"}`,
    platform_ref: { service_id: "s1", ...ref },
    ...extra,
  });

describe("nodeRows", () => {
  it("keeps a list without Railway flat and ungrouped", () => {
    const rows = nodeRows([mon("k1", "web-1"), mon("k2", "web-2")]);
    expect(rows.map((r) => [r.m.name, r.kind, r.group])).toEqual([
      ["web-1", "machine", ""],
      ["web-2", "machine", ""],
    ]);
  });

  it("lists machines, then each service's sum row and its replicas, Ket's own first", () => {
    const rows = nodeRows([
      rw("r1", "ket@b", { kind: "replica", service: "ket" }, { self: true }),
      rw("r2", "rw.ket.0f1e2d3c", { kind: "replica", service: "ket" }),
      rw("r3", "ket@a", { kind: "replica", service: "ket" }, { self: true }),
      mon("k1", "web-1"),
      rw("p1", "rw.postgres", { kind: "service", service: "Postgres", service_id: "s2" }),
      rw("s1", "rw.ket", { kind: "service", service: "ket" }),
      rw("p2", "rw.postgres.9a8b7c6d", { kind: "replica", service_id: "s2" }),
    ]);
    expect(rows.find((r) => r.kind === "service")?.regions).toEqual([]);
    expect(rows.map((r) => [r.m.name, r.kind, r.replicas ?? null, r.group])).toEqual([
      ["web-1", "machine", null, "machines"],
      ["rw.ket", "service", 3, "railway"],
      ["ket@a", "replica", null, "railway"],
      ["ket@b", "replica", null, "railway"],
      ["rw.ket.0f1e2d3c", "replica", null, "railway"],
      ["rw.postgres", "service", 1, "railway"],
      ["rw.postgres.9a8b7c6d", "replica", null, "railway"],
    ]);
  });

  it("folds a service past REPLICAS_SHOWN replicas into a 'more' row until it is opened", () => {
    const ms = [
      rw("s1", "rw.ket", { kind: "service", service: "ket" }),
      ...Array.from({ length: 11 }, (_, i) => rw(`r${i}`, `rw.ket.${i}`, { kind: "replica" })),
    ];
    const folded = nodeRows(ms);
    expect(folded.map((r) => r.kind)).toEqual([
      "service",
      ...Array(REPLICAS_SHOWN).fill("replica"),
      "more",
    ]);
    expect(folded.at(-1)?.replicas).toBe(11 - REPLICAS_SHOWN);
    expect(folded[0].replicas).toBe(11);
    const opened = nodeRows(ms, new Set(["railway:s1"]));
    expect(opened.filter((r) => r.kind === "replica")).toHaveLength(11);
    expect(opened.some((r) => r.kind === "more")).toBe(false);
  });

  it("still lists replicas whose service row is on a later page", () => {
    const rows = nodeRows([rw("r1", "rw.api.0001", { kind: "replica" })]);
    expect(rows.map((r) => r.kind)).toEqual(["replica"]);
  });
});

describe("replicaOf", () => {
  const items = [
    { node: "ket@10.0.0.4", replica_id: "rep-a", monitor_id: null },
    { node: "ket@10.0.0.5", replica_id: null, monitor_id: "r9" },
  ] as unknown as Replica[];

  it("joins by replica id, the adopted node or the monitor id", () => {
    expect(replicaOf(rw("r1", "ket@a", { replica_id: "rep-a" }), items)?.node).toBe("ket@10.0.0.4");
    expect(replicaOf(rw("r2", "ket@b", { node: "ket@10.0.0.5" }), items)?.node).toBe(
      "ket@10.0.0.5",
    );
    expect(replicaOf(rw("r9", "ket@c", {}), items)?.node).toBe("ket@10.0.0.5");
    expect(replicaOf(rw("r3", "rw.x", { replica_id: "other" }), items)).toBeUndefined();
    expect(replicaOf(rw("r3", "rw.x", {}), undefined)).toBeUndefined();
  });
});

describe("ratioByMonitor", () => {
  it("divides usage by the limit at the same time, capped at 1", () => {
    const usage = [
      {
        labels: { monitor: "a" },
        points: [
          [1, 0.5],
          [2, 3],
          [3, null],
          [4, 1],
        ] as [number, number | null][],
      },
      { labels: { monitor: "b" }, points: [[1, 1]] as [number, number | null][] },
    ];
    const limit = [
      {
        labels: { monitor: "a" },
        points: [
          [1, 2],
          [2, 2],
          [3, 2],
          [4, 0],
        ] as [number, number | null][],
      },
    ];
    const out = ratioByMonitor(usage, limit);
    expect(out.get("a")).toEqual([0.25, 1, null, null]);
    expect(out.has("b")).toBe(false);
  });
});

describe("labels", () => {
  it("names regions, roles and statuses", () => {
    expect(regionName("europe-west4-drams3a")).toBe("Amsterdam");
    expect(regionName("mars-1")).toBe("mars-1");
    expect(rolesText(["edge", "api", "query", "ai", "scripts", "jobs", "state"])).toBe("all");
    expect(rolesText(["edge", "api"])).toBe("edge, api");
    expect(rolesText([])).toBe("");
    expect(statusText("NOT_RUNNING")).toBe("Not running");
  });
});

describe("remoteNode", () => {
  it("names the replica of a span from another node only", () => {
    const span = {
      attributes: {
        "ket.node": "ket@10.0.0.7",
        "ket.replica_id": "rep-b",
        "ket.replica_region": "us-west2",
      },
    };
    expect(remoteNode(span, "ket@10.0.0.4")).toEqual({
      node: "ket@10.0.0.7",
      replica: "rep-b",
      region: "us-west2",
    });
    expect(remoteNode(span, "ket@10.0.0.7")).toBeNull();
    expect(remoteNode({ attributes: {} }, "ket@10.0.0.4")).toBeNull();
  });
});
