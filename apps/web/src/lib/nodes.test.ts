import { describe, expect, it } from "vitest";
import { parseLabels } from "@/components/nodes/add-node";
import { keyCount } from "@/components/nodes/profiles";
import {
  alertHref,
  applyPatch,
  diffPatch,
  filterKeeps,
  formTree,
  isLocked,
  patternError,
  setPath,
  sourceOf,
  toggleLock,
} from "@/lib/nodes";

describe("formTree", () => {
  const schema = {
    $defs: {
      Duration: {
        anyOf: [{ type: "integer" }, { type: "string", pattern: "^[0-9]+(ms|s|m|h|d)$" }],
      },
      Lock: { anyOf: [{ enum: ["none", "all"] }, { type: "array" }] },
      FilterSpec: { type: "object", properties: { include: { type: "array" } } },
    },
    properties: {
      flush_interval: { $ref: "#/$defs/Duration" },
      compression: { anyOf: [{ enum: ["zstd", "gzip"] }, { type: "null" }] },
      drop_labels: { type: "array", items: { type: "string" } },
      labels: { type: "object", additionalProperties: { type: "string" } },
      lock: { $ref: "#/$defs/Lock" },
      collectors: {
        type: "object",
        properties: {
          disk: {
            type: "object",
            properties: {
              enabled: { type: "boolean" },
              filters: { type: "object", additionalProperties: { $ref: "#/$defs/FilterSpec" } },
            },
          },
        },
      },
    },
  };
  it("maps schema shapes to fields", () => {
    const tree = formTree(schema);
    const kind = (k: string) => tree.find((n) => n.key === k)?.kind;
    expect(kind("flush_interval")).toBe("duration");
    expect(kind("compression")).toBe("enum");
    expect(tree.find((n) => n.key === "compression")?.options).toEqual(["zstd", "gzip"]);
    expect(kind("drop_labels")).toBe("list");
    expect(kind("labels")).toBe("map");
    expect(kind("lock")).toBe("lock");
    const disk = tree.find((n) => n.key === "collectors")?.children?.[0];
    expect(disk?.children?.map((c) => [c.path.join("."), c.kind])).toEqual([
      ["collectors.disk.enabled", "boolean"],
      ["collectors.disk.filters", "filters"],
    ]);
  });
});

describe("config patches", () => {
  it("sets and prunes paths", () => {
    const a = setPath({}, ["collectors", "cpu", "interval"], "5s");
    expect(a).toEqual({ collectors: { cpu: { interval: "5s" } } });
    expect(setPath(a, ["collectors", "cpu", "interval"], undefined)).toEqual({});
  });
  it("applies null as removal and diffs back to the same patch", () => {
    const base = { a: 1, b: { c: 2, d: 3 } };
    const patch = { a: null, b: { c: 5 } };
    const next = applyPatch(base, patch);
    expect(next).toEqual({ b: { c: 5, d: 3 } });
    expect(diffPatch(base, next)).toEqual(patch);
    expect(diffPatch(base, base)).toBeUndefined();
  });
  it("finds a key's source through its parents", () => {
    expect(sourceOf({ collectors: "profile:krp_1" }, ["collectors", "cpu", "interval"])).toBe(
      "profile:krp_1",
    );
    expect(sourceOf({}, ["x"])).toBeNull();
  });
});

describe("locks", () => {
  it("locks a path and its children", () => {
    const lock = toggleLock("none", "transport");
    expect(lock).toEqual(["transport"]);
    expect(isLocked(lock, "transport.endpoint")).toBe(true);
    expect(isLocked(lock, "transports")).toBe(false);
    expect(toggleLock(lock, "transport")).toBe("none");
    expect(isLocked("all", "anything")).toBe(true);
  });
});

describe("filters", () => {
  it("matches globs and /regex/ with exclude winning", () => {
    const spec = { include: ["/data*", "/"], exclude: ["/data/tmp"] };
    expect(["/", "/data", "/data/tmp", "/boot"].filter((m) => filterKeeps(spec, m))).toEqual([
      "/",
      "/data",
    ]);
    expect(filterKeeps({ include: ["/^eth[0-9]$/"] }, "eth0")).toBe(true);
    expect(filterKeeps({}, "anything")).toBe(true);
    expect(patternError("/(/")).not.toBeNull();
    expect(patternError("eth*")).toBeNull();
  });
});

describe("helpers", () => {
  it("parses labels", () => {
    expect(parseLabels("role=web\ndc = fra1")).toEqual({ role: "web", dc: "fra1" });
    expect(parseLabels("")).toEqual({});
    expect(parseLabels("nope")).toBeNull();
  });
  it("counts a profile's keys", () => {
    expect(keyCount({ a: 1, b: { c: 2, d: [1, 2] } })).toBe(3);
    expect(keyCount({})).toBe(0);
  });
  it("links a new alert rule for a node metric", () => {
    const href = alertHref("/o/p/e", {
      metric: "system.cpu.utilization",
      monitor: "web-1",
      name: "web-1 CPU",
    });
    const q = new URLSearchParams(href.split("?")[1]);
    expect(q.get("new")).toBe("krm.metric");
    expect(q.get("f.metric")).toBe("system.cpu.utilization");
    expect(q.get("f.monitor")).toBe("web-1");
    expect(q.get("name")).toBe("web-1 CPU");
  });
});
