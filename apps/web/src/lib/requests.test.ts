// Request analysis helpers (13 §19): critical path, self time, the post-response split, the flamegraph layout, link
// paths and the id box.
import { describe, expect, it } from "vitest";
import {
  criticalPath,
  type EdgeHttpLog,
  flame,
  idKind,
  isRay,
  ketSpans,
  linkHref,
  mergeLogs,
  normalizeId,
  type ReqSpan,
  raysOf,
  responseEnd,
  scriptLogs,
  selfTime,
  spanCategory,
  spanLabel,
  splitPhase,
  waterfallSpans,
} from "./requests";

const span = (
  id: string,
  parent: string | null,
  start: number,
  end: number,
  x: Partial<ReqSpan> = {},
): ReqSpan => ({
  span_id: id,
  parent_span_id: parent,
  name: id,
  kind: "internal",
  status: "ok",
  status_message: null,
  start_us: start,
  duration_us: end - start,
  cached: false,
  phase: "pre_response",
  aggregate: null,
  attributes: {},
  events: [],
  links: [],
  ...x,
});

describe("criticalPath", () => {
  it("follows the child that ends last, then the sequential siblings before it", () => {
    const spans = [
      span("root", null, 0, 100),
      span("auth", "root", 0, 10), // sequential, before handle: on the path
      span("handle", "root", 12, 95),
      span("cache", "handle", 14, 20), // concurrent with upstream's start? no: before it, on the path
      span("upstream", "handle", 22, 94),
      span("log", "handle", 30, 40), // overlaps upstream: not on the path
      span("side", "root", 5, 30), // overlaps handle and ends before it ends: not on the path
    ];
    const p = criticalPath(spans);
    expect([...p].sort()).toEqual(["auth", "cache", "handle", "root", "upstream"].sort());
    expect(p.has("log")).toBe(false);
    expect(p.has("side")).toBe(false);
  });

  it("counts post-response work after the root's last byte (children ending past their parent)", () => {
    const spans = [
      span("root", null, 0, 50),
      span("handle", "root", 1, 49),
      span("decide", "root", 52, 60, { phase: "post_response" }),
    ];
    const p = criticalPath(spans);
    expect(p.has("decide")).toBe(true);
    expect(p.has("handle")).toBe(true);
  });

  it("treats a span whose parent is missing as a root", () => {
    expect(criticalPath([span("a", "gone", 0, 5)]).has("a")).toBe(true);
  });
});

describe("selfTime", () => {
  it("subtracts the union of the children, clipped to the span", () => {
    const spans = [
      span("p", null, 0, 100),
      span("a", "p", 10, 40),
      span("b", "p", 30, 50), // overlaps a: union 10..50
      span("c", "p", 90, 130), // clipped to 90..100
    ];
    expect(selfTime(spans[0], spans)).toBe(100 - 40 - 10);
    expect(selfTime(spans[1], spans)).toBe(30);
  });
});

describe("post-response split", () => {
  const spans = [
    span("root", null, 0, 200, {
      events: [{ name: "response.end", offset_us: 150, attributes: {} }],
    }),
    span("handle", "root", 1, 149),
    span("observe", "root", 151, 180, { phase: "post_response" }),
    span("write", "root", 181, 199, { phase: "post_response" }),
  ];

  it("splits spans by phase", () => {
    const { pre, post } = splitPhase(spans);
    expect(pre.map((s) => s.span_id)).toEqual(["root", "handle"]);
    expect(post.map((s) => s.span_id)).toEqual(["observe", "write"]);
  });

  it("puts the marker at the root's response.end event, else at the summary duration", () => {
    expect(responseEnd(spans, { duration_us: 999 })).toBe(150);
    expect(responseEnd([span("r", null, 0, 10)], { duration_us: 8 })).toBe(8);
  });
});

describe("flame", () => {
  const spans = [
    span("root", null, 0, 100),
    span("b", "root", 50, 90),
    span("a", "root", 0, 40),
    span("a1", "a", 10, 20),
  ];

  it("lays out boxes by depth in tree order", () => {
    const boxes = flame(spans, 0, 100);
    expect(boxes.map((b) => [b.span.span_id, b.depth])).toEqual([
      ["root", 0],
      ["a", 1],
      ["a1", 2],
      ["b", 1],
    ]);
    expect(boxes[3].left).toBe(50);
    expect(boxes[3].width).toBe(40);
  });

  it("clips to a zoomed view and drops boxes outside it", () => {
    const boxes = flame(spans, 40, 60);
    expect(boxes.map((b) => b.span.span_id)).toEqual(["root", "a", "b"]);
    const b = boxes.find((x) => x.span.span_id === "b");
    expect(b?.left).toBe(50);
    expect(b?.width).toBe(50);
  });

  it("labels aggregate spans with their count", () => {
    expect(
      spanLabel(
        span("ai.stream", null, 0, 1, { aggregate: { count: 412, total_us: 1, max_us: 1 } }),
      ),
    ).toBe("ai.stream ×412");
  });
});

describe("spanCategory", () => {
  it("groups spans by name for the flamegraph colors", () => {
    const cases: [string, string][] = [
      ["sql.query", "db"],
      ["db.query", "db"],
      ["analytics.query", "db"],
      ["ket.route", "ket"],
      ["ops.run", "ket"],
      ["ingest.decode", "ket"],
      ["script.invoke", "script"],
      ["kex.compile", "script"],
      ["http.send", "http"],
      ["net.connect", "http"],
      ["ai.handle", "ai"],
      ["ai.cache", "cache"],
      ["cache.hits", "cache"],
      ["webhooks.enqueue", "queue"],
      ["ingest.wal_append", "queue"],
      ["jobs.run", "queue"],
      ["ingest.hooks", "hooks"],
      ["ai.hooks.check", "hooks"],
    ];
    for (const [name, c] of cases) expect([name, spanCategory(name)]).toEqual([name, c]);
  });
});

describe("links and ids", () => {
  it("prefixes the API's env-relative href; a flag explain links back with ?from", () => {
    const base = "/acme/app/production";
    expect(
      linkHref(
        { kind: "ai_request", id: "air_1", parent: null, href: "/ai/requests/air_1" },
        base,
        "req_1",
      ),
    ).toBe("/acme/app/production/ai/requests/air_1");
    expect(
      linkHref(
        { kind: "flag_explain", id: "beta", parent: null, href: "/flags/beta/explain" },
        base,
        "req_1",
      ),
    ).toBe("/acme/app/production/flags/beta/explain?from=req_1");
    expect(linkHref({ kind: "job", id: "1", parent: null, href: null }, base, "req_1")).toBeNull();
  });

  it("classifies pasted ids", () => {
    expect(idKind("req_01jf8x2m4kq7w3v9b5n6t0r1yz")).toBe("request");
    expect(idKind(" air_01jf8x2m4kq7w3v9b5n6t0r1yz ")).toBe("request");
    expect(idKind("0193A1B2C3D4E5F60718293A4B5C6D7E")).toBe("trace");
    expect(idKind("checkout-7f3a:2")).toBe("client");
    expect(idKind("not an id")).toBeNull();
    expect(idKind("")).toBeNull();
    expect(normalizeId("0193A1B2C3D4E5F60718293A4B5C6D7E")).toBe(
      "0193a1b2c3d4e5f60718293a4b5c6d7e",
    );
    expect(normalizeId("Checkout-7F")).toBe("Checkout-7F");
  });
});

describe("edge spans (27 §11.2, #568)", () => {
  const log = { status: 200, total_ms: 12, upstream_ms: 9, edge_region: "us-west2" } as EdgeHttpLog;
  const own = [span("root", null, 0, 8_000), span("child", "root", 1_000, 3_000)];
  const trace = { edge_queue_us: 2_000, edge_region: "us-west2" } as never;

  it("draws edge, queue and upstream around Ket's root, shifted to start at 0", () => {
    const { spans, offsetUs } = waterfallSpans({
      spans: own,
      trace,
      edge: { http_log: log } as never,
    });
    const by = Object.fromEntries(spans.map((s) => [s.name, s]));
    expect(offsetUs).toBe(2_000);
    expect(by["railway.edge us-west2"]).toMatchObject({ start_us: 0, duration_us: 12_000 });
    expect(by["edge.queue"]).toMatchObject({ start_us: 0, duration_us: 2_000 });
    expect(by["edge.upstream"]).toMatchObject({ start_us: 2_000, duration_us: 9_000 });
    expect(by.root).toMatchObject({ start_us: 2_000, parent_span_id: "edge.synthetic.upstream" });
    expect(by.child.start_us).toBe(3_000);
  });

  it("keeps the edge long enough for the queue and upstream when the log's total is short", () => {
    const short = { ...log, total_ms: 1 };
    const { spans } = waterfallSpans({ spans: own, trace, edge: { http_log: short } as never });
    expect(spans[0].duration_us).toBe(11_000);
  });

  it("leaves Railway's real spans as they are, and the flamegraph without them", () => {
    const real = [
      span("edge", null, 0, 20_000, { attributes: { "ket.source": "railway" } }),
      span("root", "edge", 5_000, 13_000),
    ];
    const out = waterfallSpans({ spans: real, trace, edge: { http_log: log } as never });
    expect(out).toEqual({ spans: real, offsetUs: 5_000 });
    expect(ketSpans(real)).toMatchObject([{ span_id: "root", start_us: 0 }]);
  });

  it("is Ket's spans alone without an edge log", () => {
    expect(waterfallSpans({ spans: own, trace, edge: null })).toEqual({ spans: own, offsetUs: 0 });
  });
});

describe("Cloudflare (28 §14, #584)", () => {
  const TS = "2026-12-10T10:00:00.000Z";
  const at = (ms: number) => new Date(Date.parse(TS) + ms).toISOString();
  const log = (x: Partial<EdgeHttpLog>) =>
    ({
      edge_kind: "cloudflare",
      status: 200,
      total_ms: 40,
      upstream_ms: 20,
      edge_region: "FRA",
      ...x,
    }) as EdgeHttpLog;
  const own = [span("root", null, 0, 8_000)];
  const trace = { ts: TS, edge_queue_us: 0, edge_region: "FRA" } as never;

  it("draws the edge from its own start, without a queue nobody measured", () => {
    const { spans, offsetUs } = waterfallSpans({
      spans: own,
      trace,
      edge: { http_log: log({ ts: at(-12) }) } as never,
    });
    expect(offsetUs).toBe(12_000);
    expect(spans.map((s) => [s.name, s.start_us, s.duration_us])).toEqual([
      ["cloudflare.edge FRA", 0, 40_000],
      ["edge.upstream", 12_000, 20_000],
      ["root", 12_000, 8_000],
    ]);
  });

  it("starts at Ket's root when the clocks disagree", () => {
    for (const ts of [at(5), at(-30_000)])
      expect(
        waterfallSpans({ spans: own, trace, edge: { http_log: log({ ts }) } as never }).offsetUs,
      ).toBe(0);
  });

  it("knows a ray id with and without the data center, and lists the request's rays once", () => {
    for (const id of ["8f3a1c2d4e5f6071", "8f3a1c2d4e5f6071-FRA"]) expect(isRay(id)).toBe(true);
    for (const id of ["8F3A1C2D4E5F6071", "8f3a1c2d4e5f6071-fra", "8f3a1c2d4e5f607"])
      expect(isRay(id)).toBe(false);
    const links = ["8f3a1c2d4e5f6071", "8f3a1c2b99aa0b1c-AMS"].map((id) => ({
      kind: "cloudflare_ray",
      id,
    }));
    const t = { edge_kind: "cloudflare", edge_request_id: "8f3a1c2d4e5f6071-FRA" };
    expect(raysOf({ trace: t, links } as never)).toEqual(["8f3a1c2d4e5f6071", "8f3a1c2b99aa0b1c"]);
    // a Worker without the SDK: the HTTP row names the ray its lines are stored under
    const edge = { http_log: { cloudflare: { parent_ray_id: "8f3a1c2b99aa0b1d" } } };
    expect(raysOf({ trace: t, links, edge } as never)).toEqual([
      "8f3a1c2d4e5f6071",
      "8f3a1c2b99aa0b1c",
      "8f3a1c2b99aa0b1d",
    ]);
    // another edge's id is no ray
    expect(raysOf({ trace: { ...t, edge_kind: "railway" }, links: [] } as never)).toEqual([]);
  });

  it("puts script lines and Worker lines in one list, at their own time", () => {
    const line = {
      name: "log",
      offset_us: 7_000,
      attributes: { "log.level": "warn", "log.message": "slow" },
    };
    const spans = [
      span("worker", null, 0, 20_000, { attributes: { "ket.source": "cloudflare" } }),
      // Ket's root began 5 ms after the Worker
      span("root", "worker", 5_000, 13_000, { events: [line as never] }),
    ];
    const script = scriptLogs(spans, { ts: TS, trace_id: "t" });
    expect(script).toMatchObject([{ ts: at(2), severity_number: 13, body: "slow", scope: "root" }]);
    const worker = { ...script[0], ts: at(-3), service: "shop-api", body: "start" };
    expect(mergeLogs(script, [worker], [worker]).map((l) => l.body)).toEqual(["start", "slow"]);
  });
});
