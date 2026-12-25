import { describe, expect, it } from "vitest";
import {
  type Annotation,
  canDelete,
  canEdit,
  clusterMarks,
  colorVar,
  entityPath,
  KINDS,
  parseShown,
  placeMarks,
  presetFor,
  queryRange,
  rangeAround,
  shownParam,
  shows,
  toggleKind,
} from "./annotations";

const T0 = 1_796_000_000;
const DAY = 86_400;
const at = (days: number) => new Date((T0 + days * DAY) * 1000).toISOString();
let n = 0;
const ann = (over: Partial<Annotation> = {}): Annotation => ({
  id: `ann_${String(n++).padStart(3, "0")}`,
  project_id: "prj_1",
  env_id: null,
  scope: "project",
  scope_id: null,
  starts_at: at(1),
  ends_at: null,
  open: false,
  text: "x",
  kind: "manual",
  source: "member",
  source_ref: null,
  tags: [],
  color: "chart-1",
  url: null,
  created_by: null,
  hidden: false,
  visible: true,
  grafana: [],
  created_at: at(1),
  updated_at: at(1),
  ...over,
});
// ten days on 1000 px: 100 px a day
const g = { left: 50, width: 1000, height: 200, below: 28, min: T0, max: T0 + 10 * DAY };

describe("placeMarks", () => {
  it("puts moments and ranges on the scale, oldest first, ranges clipped to the plot", () => {
    const marks = placeMarks(
      [
        ann({ starts_at: at(5) }),
        ann({ starts_at: at(-2), ends_at: at(1.5) }),
        ann({ starts_at: at(8), ends_at: at(20) }),
      ],
      g,
    );
    expect(marks.map(({ x, end }) => [x, end])).toEqual([
      [0, 150],
      [500, undefined],
      [800, 1000],
    ]);
  });

  it("drops what is outside, but keeps a moment of the last bucket on the right edge", () => {
    const list = [
      ann({ starts_at: at(-1) }),
      ann({ starts_at: at(-3), ends_at: at(-1) }),
      ann({ starts_at: at(10.6) }),
      ann({ starts_at: at(11.5) }),
    ];
    expect(placeMarks(list, g)).toHaveLength(0);
    expect(placeMarks(list, g, DAY).map((m) => m.x)).toEqual([1000]);
  });

  it("draws nothing on a scale without a width", () => {
    expect(placeMarks([ann()], { ...g, max: g.min })).toEqual([]);
    expect(placeMarks([ann()], { ...g, width: 0 })).toEqual([]);
  });
});

describe("clusterMarks", () => {
  const cluster = (...days: number[]) =>
    clusterMarks(
      placeMarks(
        days.map((d) => ann({ starts_at: at(d) })),
        g,
      ),
      24,
    ).map((c) => [c.x, c.marks.length]);

  it("groups icons that would overlap and leaves the rest alone", () => {
    expect(cluster(1, 1.1, 1.2, 5)).toEqual([
      [110, 3],
      [500, 1],
    ]);
  });

  it("measures from a cluster's first icon, so a long run does not chain into one", () => {
    expect(cluster(1, 1.2, 1.4, 1.6).map(([, count]) => count)).toEqual([2, 2]);
  });
});

describe("the toggle", () => {
  it("round-trips through the URL", () => {
    expect(parseShown(undefined)).toBe("all");
    expect(parseShown("off")).toBe("off");
    expect(parseShown("incident,deploy,nope")).toEqual(["deploy", "incident"]);
    expect(parseShown("nope")).toBe("all");
    expect(shownParam("all")).toBeUndefined();
    expect(shownParam(["deploy", "incident"])).toBe("deploy,incident");
  });

  it("turns kinds off and on again", () => {
    const some = toggleKind("all", "flag");
    expect(shows(some, "flag")).toBe(false);
    expect(shows(some, "deploy")).toBe(true);
    expect(toggleKind(some, "flag")).toBe("all");
    expect(toggleKind(["deploy"], "deploy")).toBe("off");
    expect(toggleKind("off", "deploy")).toEqual(["deploy"]);
    expect(KINDS.every((k) => !shows("off", k))).toBe(true);
  });
});

describe("rows", () => {
  it("automatic and Grafana's own are not deleted here", () => {
    expect([canEdit(ann()), canDelete(ann())]).toEqual([true, true]);
    expect([canEdit(ann({ source: "auto" })), canDelete(ann({ source: "auto" }))]).toEqual([
      false,
      false,
    ]);
    expect([canEdit(ann({ source: "grafana" })), canDelete(ann({ source: "grafana" }))]).toEqual([
      true,
      false,
    ]);
  });

  it("leads to what an automatic one is about", () => {
    const auto = (over: Partial<Annotation>) => entityPath(ann({ source: "auto", ...over }));
    expect(auto({ kind: "flag", tags: ["flag:new/checkout"] })).toBe("/flags/new%2Fcheckout");
    expect(auto({ kind: "deploy", tags: ["release:1.4.0"] })).toBe("/releases/1.4.0");
    expect(auto({ kind: "deploy" })).toBe("/releases");
    expect(entityPath(ann())).toBeNull();
  });

  it("lets only the palette into a style", () => {
    expect(colorVar("chart-3")).toBe("var(--chart-3)");
    expect(colorVar("red;background:url(x)")).toBe("var(--chart-1)");
  });

  it("opens on a range that shows it", () => {
    const now = (T0 + 20 * DAY) * 1000;
    expect(presetFor(ann({ starts_at: at(19.9) }), now)).toBe("24h");
    expect(presetFor(ann({ starts_at: at(14) }), now)).toBe("7d");
    expect(presetFor(ann({ starts_at: at(-300) }), now)).toBe("90d");
    const r = rangeAround(ann({ starts_at: at(18) }), now);
    expect(r).toEqual({ from: at(11).slice(0, 10), to: at(20).slice(0, 10) });
  });
});

describe("queryRange", () => {
  it("is the same for charts of one range, whatever their bucket starts", () => {
    const a = queryRange(T0, T0 + 7 * DAY, DAY);
    expect(queryRange(T0 + 600, T0 + 7 * DAY + 600, DAY)).toEqual(a);
    expect(Date.parse(a.from)).toBeLessThanOrEqual(T0 * 1000);
    expect(Date.parse(a.to)).toBeGreaterThanOrEqual((T0 + 8 * DAY) * 1000);
  });
});
