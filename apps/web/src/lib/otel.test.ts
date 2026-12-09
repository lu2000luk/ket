import { describe, expect, it } from "vitest";
import {
  type FedLog,
  federatedPick,
  fedLogRow,
  fedTraceRow,
  fillBuckets,
  fmtDuration,
  labelSide,
  type ObsSource,
  parseSources,
  type Span,
  serviceColors,
  ticks,
  toLogSearch,
  toTraceSearch,
  waterfall,
} from "./otel";

const span = (
  span_id: string,
  parent: string | null,
  offset: number,
  dur: number,
  service = "api",
): Span => ({
  span_id,
  parent_span_id: parent,
  name: span_id,
  kind: "internal",
  status: "unset",
  status_message: null,
  service,
  scope: null,
  ts: "2026-12-01T00:00:00Z",
  offset_ns: offset,
  duration_ns: dur,
  attributes: {},
  resource: {},
  events: [],
  links: [],
  user_id: null,
  distinct_id: null,
  session_id: null,
});

describe("waterfall", () => {
  const spans = [
    span("c2", "root", 600, 200),
    span("root", null, 0, 1000),
    span("c1", "root", 100, 300),
    span("g1", "c1", 150, 100),
    span("orphan", "missing", 50, 10),
  ];

  it("orders parents before children, siblings by start, orphans as roots", () => {
    const rows = waterfall(spans);
    expect(rows.map((r) => [r.span.span_id, r.depth])).toEqual([
      ["root", 0],
      ["c1", 1],
      ["g1", 2],
      ["c2", 1],
      ["orphan", 0],
    ]);
    expect(rows[0]).toMatchObject({ left: 0, width: 100, children: 2 });
    expect(rows[1].left).toBe(10);
  });

  it("hides a collapsed span's descendants", () => {
    expect(waterfall(spans, new Set(["c1"])).map((r) => r.span.span_id)).toEqual([
      "root",
      "c1",
      "c2",
      "orphan",
    ]);
  });

  it("survives a span that is its own parent", () => {
    expect(waterfall([span("a", "a", 0, 1)]).map((r) => r.depth)).toEqual([0]);
  });
});

describe("fmtDuration", () => {
  it("reads at each scale", () => {
    expect(fmtDuration(0.84)).toBe("840 µs");
    expect(fmtDuration(4.2)).toBe("4.20 ms");
    expect(fmtDuration(12.44)).toBe("12.4 ms");
    expect(fmtDuration(1250)).toBe("1.25 s");
    expect(fmtDuration(125_000)).toBe("2 m 05 s");
  });
});

describe("ticks", () => {
  it("gives 3-6 round steps from 0", () => {
    expect(ticks(1000)).toEqual([0, 200, 400, 600, 800, 1000]);
    expect(ticks(0)).toEqual([0]);
    expect(ticks(73).length).toBeLessThanOrEqual(6);
  });
});

it("colors services by first appearance", () => {
  const m = serviceColors([
    span("a", null, 0, 1, "web"),
    span("b", "a", 0, 1, "api"),
    span("c", "a", 0, 1, "web"),
  ]);
  expect([...m]).toEqual([
    ["web", 1],
    ["api", 2],
  ]);
});

describe("labelSide", () => {
  it("puts the label after the bar only when it fits there", () => {
    expect(labelSide(0, 50, 400)).toBe("after");
    // 70% end fits at 1280 but not in a narrow track
    expect(labelSide(40, 30, 900)).toBe("after");
    expect(labelSide(40, 30, 160)).toBe("before");
    expect(labelSide(0, 100, 400)).toBe("inside");
  });
});

describe("fillBuckets", () => {
  it("fills the empty buckets between the first and last", () => {
    const b = (min_ms: number, max_ms: number, count: number) => ({ min_ms, max_ms, count });
    expect(fillBuckets([b(0, 2, 3), b(2, 4, 1), b(32, 64, 2)])).toEqual([
      b(0, 2, 3),
      b(2, 4, 1),
      b(4, 8, 0),
      b(8, 16, 0),
      b(16, 32, 0),
      b(32, 64, 2),
    ]);
    expect(fillBuckets([])).toEqual([]);
  });
});

describe("federated sources", () => {
  const src = (name: string, type: ObsSource["type"] = "integration"): ObsSource => ({
    name,
    type,
    kind: "tempo",
    signals: ["traces"],
    status: "ok",
    error: null,
    integration_id: null,
    importable: false,
  });
  const available = [src("local", "local"), src("tempo")];

  it("reads ?sources= and knows when the read leaves Ket's own tables", () => {
    expect(parseSources("local,tempo")).toEqual(["local", "tempo"]);
    expect(parseSources("")).toBeUndefined();
    expect(federatedPick(available, undefined)).toBe(true);
    expect(federatedPick(available, ["local"])).toBe(false);
    expect(federatedPick([src("local", "local")], undefined)).toBe(false);
    // a picked name no source has does not count
    expect(federatedPick(available, ["local", "gone"])).toBe(false);
  });

  it("maps federated rows onto the grid rows", () => {
    const tr = fedTraceRow({
      trace_id: "t1",
      root_service: null,
      root_name: "GET /",
      start_ms: 0,
      duration_ms: 12,
      span_count: 3,
      error_count: 0,
      source: "tempo",
    });
    expect(tr).toMatchObject({
      start: "1970-01-01T00:00:00.000Z",
      root_service: "",
      source: "tempo",
    });
    const rec: FedLog = {
      time_ns: 1_500_000,
      service: "api",
      severity_number: 17,
      severity_text: "ERROR",
      body: "boom",
      trace_id: null,
      span_id: null,
      attributes: null,
      source: "loki",
    };
    expect(fedLogRow(rec)).toMatchObject({
      ts: "1970-01-01T00:00:00.001Z",
      severity: "error",
      attributes: {},
    });
    expect(fedLogRow({ ...rec, severity_number: null, severity_text: "WARN" }).severity).toBe(
      "warn",
    );
  });

  it("turns list inputs into federated queries", () => {
    const from = "2026-01-01T00:00:00.000Z";
    expect(toTraceSearch({ from, errors: true, q: "checkout", limit: 50 })).toMatchObject({
      from_ms: Date.parse(from),
      status: "error",
      span_name: "checkout",
      limit: 50,
    });
    expect(
      toLogSearch({
        from,
        severity: "warn",
        service: "api",
        attributes: [{ key: "k", value: "v" }],
      }),
    ).toMatchObject({ min_severity: 13, services: ["api"], attributes: [["k", "v"]] });
  });
});
