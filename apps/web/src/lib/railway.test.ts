import { describe, expect, it } from "vitest";
import {
  daysText,
  editorRegions,
  layoutText,
  progress,
  rolesOf,
  rolesPatch,
  rolesValue,
  sameLayout,
  setRegion,
  usdDelta,
  windowsInput,
} from "./railway";

const ALL = ["edge", "api", "query", "ai", "scripts", "jobs", "state"];
const NAMES = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "Every day"];

describe("railway helpers", () => {
  it("edits layouts within 0..64 and compares them without empty regions", () => {
    expect(setRegion({ "us-west2": 2 }, "us-west2", 99)).toEqual({ "us-west2": 64 });
    expect(setRegion({ "us-west2": 2 }, "us-west2", -1)).toEqual({ "us-west2": 0 });
    expect(sameLayout({ a: 1, b: 0 }, { a: 1 })).toBe(true);
    expect(sameLayout({ a: 1 }, { a: 2 })).toBe(false);
    expect(layoutText({ "us-west2": 1, "europe-west4-drams3a": 3 })).toBe(
      "Amsterdam 3 · California 1",
    );
    expect(layoutText({})).toBe("—");
  });

  it("lists regions in use first and keeps unknown ones", () => {
    const rows = editorRegions(
      {
        regions: [
          { name: "us-west2", location: "California, USA" },
          { name: "europe-west4-drams3a", location: "Amsterdam, NL" },
        ],
        layout: { "europe-west4-drams3a": 2 },
        running: { "old-region": 1 },
      },
      {},
    );
    expect(rows.map((r) => r.name)).toEqual(["europe-west4-drams3a", "us-west2", "old-region"]);
  });

  it("follows a scale change through its steps", () => {
    const after = { a: 2, b: 1 };
    expect(progress({ state: "applying", after, status: {} }).current).toBe("send");
    expect(progress({ state: "waiting", after, status: { running: { a: 1 } } })).toMatchObject({
      current: "deploy",
      running: 1,
      target: 3,
    });
    expect(
      progress({
        state: "waiting",
        after,
        status: { running: { a: 2, b: 1 }, clustered: { a: 2 } },
      }),
    ).toMatchObject({ current: "join", clustered: 2 });
    expect(
      progress({ state: "waiting", after, status: { running: { a: 2, b: 1 } } }, false).clustered,
    ).toBeNull();
    expect(progress({ state: "failed", after, status: {} }).failed).toBe(true);
    expect(progress({ state: "done", after, status: {} }).current).toBe("done");
  });

  it("maps region roles to KET_ROLES text and patches", () => {
    expect(rolesValue([], ALL)).toBe("all");
    expect(rolesValue(["edge", "api"], ALL)).toBe("edge,api");
    expect(rolesOf("all", ALL)).toEqual(ALL);
    expect(rolesOf("edge, bogus", ALL)).toEqual(["edge"]);
    expect(rolesPatch({ a: "edge", b: "api" }, { a: "edge", b: "all", c: "edge,api" })).toEqual({
      b: null,
      c: "edge,api",
    });
    expect(rolesPatch({ a: "edge" }, {})).toEqual({ a: null });
  });

  it("validates schedule windows and names their days", () => {
    expect(windowsInput([{ days: [5, 1], from: "08:00", to: "20:00", replicas: 2 }])).toEqual([
      { days: [1, 5], from: "08:00", to: "20:00", replicas: 2 },
    ]);
    expect(windowsInput([{ days: [], from: "8:00", to: "20:00", replicas: 2 }])).toBeNull();
    expect(windowsInput([{ days: [], from: "08:00", to: "20:00", replicas: 0 }])).toBeNull();
    expect(daysText([1, 2, 3, 4, 5], NAMES)).toBe("Mon–Fri");
    expect(daysText([6, 7], NAMES)).toBe("Sat, Sun");
    expect(daysText([], NAMES)).toBe("Every day");
  });

  it("signs cost changes", () => {
    expect(usdDelta(12.4)).toBe("+$12.40");
    expect(usdDelta(-3)).toBe("−$3.00");
    expect(usdDelta(null)).toBe("—");
  });
});
