// Request analysis pages (13 §19, #259) against the mocked API, with the screenshot harness' fixtures: the list's
// filters and id box, a request's flamegraph (aggregate labels, post-response marks, keyboard), link chips only for
// links the API resolved, follow-up work, the settings tab, and the reverse "Request trace" link of a handler view.
import { fireEvent, waitFor, within } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { CodeEditorProps } from "@/components/editor/monaco";
import { boxPosition, categoryFill } from "@/components/requests/flamegraph";
import { ApiError, type OpInput, type OpName } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { RequestTraceDetail } from "@/lib/requests";
import { env, me, mockApi, org, project, signedIn } from "@/test/api";
import { renderRoute } from "@/test/render";
import { aiObsOps, REQUESTS } from "../../e2e/ai-obs.fixtures";
import { cloudflareTraceOps, otelOps } from "../../e2e/shots.otel";
import {
  cloudflareOps,
  edgeOps,
  RAY_BLOCKED,
  REQ_CF,
  REQ_CF_NOLOG,
  REQ_WORKER,
  requestOps,
  workerDetail,
} from "../../e2e/shots.requests";

// Monaco needs a real browser: the KEX editor is a textarea speaking the same props
vi.mock("@/components/editor", () => ({
  CodeEditor: (p: CodeEditorProps) => (
    <textarea
      aria-label={p.label}
      data-markers={JSON.stringify(p.markers ?? [])}
      data-completions={(p.completions ?? []).length}
      value={p.value}
      onChange={(e) => p.onChange(e.target.value)}
    />
  ),
}));

const BASE = "/acme/app/production";
const PERMS = ["analytics:read", "analytics:write", "ai:read", "scripts:read"];

type Ops = Record<string, unknown>;
const call = (f: unknown, i: OpInput) => (typeof f === "function" ? f(i) : f);

function api(over: Ops = {}, perms = PERMS) {
  const m = me({
    orgs: [
      {
        ...org("acme", [project("app", [env("production", "production")], perms)], "owner"),
        permissions: ["instance:admin"],
      },
    ],
  });
  const all: Ops = { ...requestOps, ...over };
  return mockApi({
    requests: signedIn(m),
    ops: Object.fromEntries(
      Object.entries(all).map(([k, v]) => [k, (i: OpInput) => call(v, i)]),
    ) as Partial<Record<OpName, (i: OpInput) => unknown>>,
  });
}

const detail = () =>
  structuredClone(
    (requestOps["request_traces.get"] as Record<string, unknown>) ?? {},
  ) as unknown as {
    trace: { request_id: string };
    links: { kind: string }[];
    spans: { span_id: string; name: string; attributes: Record<string, unknown> }[];
  };

describe("requests list", () => {
  it("maps URL filters to request_traces.list and opens a pasted id", async () => {
    const r = renderRoute(`${BASE}/requests?type=ai&errors=1&min_ms=3000&keep_reason=slow`, {
      api: api(),
    });
    const grid = await r.findByRole("table", { name: t("reqtrace.title") });
    await waitFor(() =>
      expect(within(grid).getAllByText("/ai/v1/chat/completions").length).toBeGreaterThan(0),
    );
    const input = r.api.calls.find((c) => c.name === "request_traces.list")?.input as OpInput;
    expect(input).toMatchObject({
      env_id: "env_production",
      type: "ai",
      has_error: true,
      min_duration_ms: 3000,
      keep_reason: "slow",
      limit: 50,
    });

    const box = r.getByLabelText(t("reqtrace.open_id"));
    await r.user.type(box, "not an id{Enter}");
    expect(box.getAttribute("aria-invalid")).toBe("true");
    await r.user.clear(box);
    await r.user.type(box, "0193A1B2C3D4E5F60718293A4B5C6D7E{Enter}");
    await waitFor(() =>
      expect(r.router.state.location.pathname).toBe(
        `${BASE}/requests/0193a1b2c3d4e5f60718293a4b5c6d7e`,
      ),
    );
  });

  it("filters by source (owner feedback 2026-12-05)", async () => {
    const r = renderRoute(`${BASE}/requests?source=ai_proxy`, { api: api() });
    await r.findByRole("table", { name: t("reqtrace.title") });
    const input = r.api.calls.find((c) => c.name === "request_traces.list")?.input as OpInput;
    expect(input).toMatchObject({ source: "ai_proxy" });
    expect(r.getByRole("button", { name: new RegExp(t("reqtrace.source.ai_proxy")) })).toBeTruthy();
  });

  it("the instance list reads request_traces.list_instance", async () => {
    const r = renderRoute("/admin/requests", { api: api() });
    expect(await r.findByText("/oauth/token")).toBeTruthy();
    expect(r.api.calls.some((c) => c.name === "request_traces.list_instance")).toBe(true);
  });
});

describe("request detail", () => {
  it("draws the flamegraph with aggregate counts, post-response marks and the critical path", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, { api: api() });
    const flame = await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    const stream = within(flame).getByRole("option", { name: /^ai\.stream ×412/ });
    expect(stream).toBeTruthy();
    expect(within(flame).getByRole("option", { name: /^ai\.observe/ }).dataset.phase).toBe(
      "post_response",
    );
    expect(within(flame).getByRole("option", { name: /^ai\.handle/ }).dataset.critical).toBe(
      "true",
    );
    // the stream overlaps the forward that ends after it: not on the path
    expect(
      within(flame).getByRole("option", { name: /^ai\.stream/ }).dataset.critical,
    ).toBeUndefined();
    expect(within(flame).getByRole("option", { name: /^kex\.compile/ }).dataset.cached).toBe(
      "true",
    );
    // follow-up work lists only what ran after the request
    const follow = r.getByRole("region", { name: t("reqtrace.follow_up") });
    expect(within(follow).getByText("ai.onResponse.durable")).toBeTruthy();
    expect(within(follow).queryByText("ai.onRequest.initialPickModel")).toBeNull();
  });

  it("keeps boxes at least 5px wide; the critical path is the stronger shade of its category", () => {
    expect(boxPosition({ left: 99.99, width: 0.01 })).toEqual({
      left: "min(99.99%, calc(100% - 5px))",
      width: "max(calc(0.01% - 1px), 5px)",
    });
    expect(categoryFill("db", false)).toContain("28%");
    expect(categoryFill("db", true)).toContain("70%");
    expect(categoryFill("ket", true)).toContain("var(--chart-5)");
  });

  it("colors boxes by category and shows the source", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, { api: api() });
    const flame = await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    const box = (name: RegExp) => within(flame).getByRole("option", { name });
    expect(box(/^ai\.handle/).dataset.category).toBe("ai");
    expect(box(/^kex\.compile/).dataset.category).toBe("script");
    // the legend lists the categories present
    expect(r.container.querySelector('span[data-category="ai"]')?.textContent).toBe(
      t("reqtrace.category.ai"),
    );
    expect(r.getAllByText(t("reqtrace.source.ai_proxy")).length).toBeGreaterThan(0);
  });

  it("shows one chip per resolved link, with the env prefix", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, { api: api() });
    await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    const chips = r.getByLabelText(t("reqtrace.linked"));
    const ai = within(chips).getByRole("link", { name: /AI request/ });
    expect(ai.getAttribute("href")).toBe(`${BASE}/ai/requests/air_01jf8x2m4kq7w3v9b5n6t0r1yz`);
    expect(
      within(chips)
        .getByRole("link", { name: /Script run/ })
        .getAttribute("href"),
    ).toContain("/scripts/scr_01h455vb4pex5vsknk084sn02s/invocations?inv=");
  });

  it("renders no chip for a link the API left out (a viewer without access)", async () => {
    const d = detail();
    // the server dropped the denied kinds and stripped their attributes; one stray attribute must not make a chip
    d.links = d.links.filter((l) => l.kind !== "ai_request");
    const handle = d.spans.find((s) => s.name === "ai.handle");
    if (handle) handle.attributes = { ...handle.attributes, "ket.link.kind": "ai_request" };
    const r = renderRoute(`${BASE}/requests/${d.trace.request_id}`, {
      api: api({ "request_traces.get": d }),
    });
    await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    expect(r.container.querySelector('[data-link-kind="ai_request"]')).toBeNull();
    expect(r.container.querySelector('[data-link-kind="script_invocation"]')).not.toBeNull();
  });

  it("says '1 error', lists Error in the legend and drops the Route fact the title already shows", async () => {
    const d = detail() as ReturnType<typeof detail> & {
      trace: { error_count: number; op: string | null; route: string };
    };
    d.trace.error_count = 1;
    d.trace.op = null;
    const r = renderRoute(`${BASE}/requests/${d.trace.request_id}`, {
      api: api({ "request_traces.get": d }),
    });
    await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    expect(r.getAllByText(/· 1 error$/).length).toBeGreaterThan(0);
    expect(r.queryByText(/1 errors/)).toBeNull();
    expect(r.getAllByText(t("reqtrace.error")).length).toBeGreaterThan(0);
    expect(r.queryByText(t("reqtrace.route"))).toBeNull();
  });

  it("renders no chips at all when the API resolved no link", async () => {
    const none = detail();
    none.links = [];
    const r = renderRoute(`${BASE}/requests/${none.trace.request_id}`, {
      api: api({ "request_traces.get": none }),
    });
    await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    expect(r.container.querySelector("[data-link-kind]")).toBeNull();
    expect(r.queryByLabelText(t("reqtrace.linked"))).toBeNull();
  });

  it("moves with j/k, opens the drawer with Enter, zooms with z and fits with f", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, { api: api() });
    const flame = await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    flame.focus();
    const active = () => document.getElementById(flame.getAttribute("aria-activedescendant") ?? "");
    await waitFor(() => expect(active()?.getAttribute("aria-label")).toMatch(/^POST \/ai/));
    fireEvent.keyDown(flame, { key: "j" });
    expect(active()?.getAttribute("aria-label")).toMatch(/^ket\.route/);
    fireEvent.keyDown(flame, { key: "j" });
    fireEvent.keyDown(flame, { key: "k" });
    expect(active()?.getAttribute("aria-label")).toMatch(/^ket\.route/);
    fireEvent.keyDown(flame, { key: "z" });
    // zoomed to ket.route (40-380 µs): the long upstream span leaves the view
    expect(within(flame).queryByRole("option", { name: /^ai\.upstream/ })).toBeNull();
    fireEvent.keyDown(flame, { key: "f" });
    expect(within(flame).getByRole("option", { name: /^ai\.upstream/ })).toBeTruthy();
    fireEvent.keyDown(flame, { key: "Enter" });
    const drawer = await r.findByRole("dialog");
    expect(within(drawer).getByText("ket.route")).toBeTruthy();
    expect(within(drawer).getByText(t("reqtrace.self_time"))).toBeTruthy();
  });

  it("says when a request was not kept", async () => {
    const r = renderRoute(`${BASE}/requests/req_gone0000000000000000`, {
      api: api({
        "request_traces.get": () => {
          throw new ApiError(404, "not_found", "request trace not found");
        },
      }),
    });
    expect(await r.findByText(t("reqtrace.missing"))).toBeTruthy();
  });

  it("switches to the waterfall, which still marks cached spans", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz?view=waterfall`, {
      api: api(),
    });
    const tree = await r.findByRole("tree", { name: t("otel.waterfall") });
    expect(within(tree).getAllByText(t("reqtrace.cached")).length).toBe(3);
  });
});

describe("request Export menu", () => {
  const exported = (i: OpInput) => ({
    request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
    trace_id: "0193a1b2c3d4e5f60718293a4b5c6d7e",
    format: i.destination ? null : i.format,
    filename: i.destination ? null : `req_01jf8x2m4kq7w3v9b5n6t0r1yz.${i.format}`,
    content_type: i.destination ? null : "application/x-protobuf",
    encoding: i.destination ? null : "base64",
    content: i.destination ? null : btoa("\x0a\x02ok"),
    bytes: 4,
    span_count: 12,
    customer_span_count: 0,
    sources: [],
    sent: i.destination
      ? { integration_id: i.destination, name: "zipkin-prod", kind: "zipkin" }
      : null,
  });

  it("downloads a format and sends to an export integration, with customer spans when asked", async () => {
    const blobs: Blob[] = [];
    const had = URL.createObjectURL;
    URL.createObjectURL = (b: Blob | MediaSource) => {
      blobs.push(b as Blob);
      return "blob:x";
    };
    const hadRevoke = URL.revokeObjectURL;
    URL.revokeObjectURL = () => {};
    try {
      const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, {
        api: api({ "request_traces.export": exported }, [...PERMS, "integrations:read"]),
      });
      await r.user.click(await r.findByRole("button", { name: t("reqtrace.export") }));
      const menu = await r.findByRole("menu");
      await r.user.click(within(menu).getByRole("menuitem", { name: "OTLP protobuf" }));
      await waitFor(() => expect(blobs).toHaveLength(1));
      expect(blobs[0].type).toBe("application/x-protobuf");
      expect(blobs[0].size).toBe(4);
      const calls = () => r.api.calls.filter((c) => c.name === "request_traces.export");
      expect(calls()[0].input).toMatchObject({
        env_id: "env_production",
        id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
        format: "otlp_proto",
        include_federated: false,
      });
      expect(
        r.api.calls.find((c) => c.name === "integrations.list")?.input as OpInput,
      ).toMatchObject({ capability: "telemetry_sink", env_id: "env_production" });

      await r.user.click(await r.findByRole("button", { name: t("reqtrace.export") }));
      const again = await r.findByRole("menu");
      await r.user.click(
        within(again).getByRole("menuitemcheckbox", { name: t("reqtrace.export.customer") }),
      );
      await r.user.click(
        within(again).getByRole("menuitem", { name: t("reqtrace.export.send_to") }),
      );
      // the submenu is still animating in (pointer-events: none): a plain click event
      fireEvent.click(await r.findByRole("menuitem", { name: /zipkin-prod/ }));
      await waitFor(() => expect(calls()).toHaveLength(2));
      expect(calls()[1].input).toMatchObject({
        destination: "int_01jfexportzipkin0000000000",
        include_federated: true,
      });
      expect(blobs).toHaveLength(1);
    } finally {
      URL.createObjectURL = had;
      URL.revokeObjectURL = hadRevoke;
    }
  });

  it("offers no Send to without integrations:read", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8x2m4kq7w3v9b5n6t0r1yz`, { api: api() });
    await r.user.click(await r.findByRole("button", { name: t("reqtrace.export") }));
    const menu = await r.findByRole("menu");
    expect(within(menu).queryByRole("menuitem", { name: t("reqtrace.export.send_to") })).toBeNull();
    expect(r.api.calls.some((c) => c.name === "integrations.list")).toBe(false);
  });
});

describe("Railway's edge (27 §11, #568)", () => {
  // vitest's mock API wants the app's ApiError for a 404 (the harness' mock server answers HTTP)
  const get = (i: OpInput) => {
    try {
      return call(edgeOps["request_traces.get"], i);
    } catch {
      throw new ApiError(404, "not_found", "request trace not found");
    }
  };
  const edgeApi = (over: Ops = {}) => api({ ...edgeOps, "request_traces.get": get, ...over });
  const REQ = "req_01jf8x2m4kq7w3v9b5n6t0r1yz";

  it("shows the Edge section: edge status, the legs, replica and Open in Railway", async () => {
    const r = renderRoute(`${BASE}/requests/${REQ}`, { api: edgeApi() });
    const edge = await r.findByRole("region", { name: t("reqtrace.edge.title") });
    expect(within(edge).getByText(t("reqtrace.edge.at_edge"))).toBeTruthy();
    expect(within(edge).getAllByText("us-west2").length).toBeGreaterThan(0);
    expect(edge.querySelector("[data-replica]")?.textContent).toContain("4f6a0b1c");
    expect(edge.querySelectorAll("[data-leg]").length).toBe(4);
    const open = within(edge).getByRole("link", { name: t("reqtrace.edge.open_railway") });
    expect(open.getAttribute("href")).toMatch(/^https:\/\/railway\.com\/project\//);
    // statuses match: no warning
    expect(within(edge).queryByRole("alert")).toBeNull();
  });

  it("warns when the client got another status from the edge", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8y7c2kq7w3v9b5n6t0r3cd`, { api: edgeApi() });
    const edge = await r.findByRole("region", { name: t("reqtrace.edge.title") });
    expect(
      within(edge).getByText(t("reqtrace.edge.mismatch", { edge: "502", ket: "200" })),
    ).toBeTruthy();
    expect(
      within(edge).getAllByText(/upstream_reset_after_response_started/, { selector: "p" }).length,
    ).toBe(2);
  });

  it("says when the edge log is not available", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8y7c2kq7w3v9b5n6t0r4ef`, { api: edgeApi() });
    expect(await r.findByText(t("reqtrace.edge.unavailable"))).toBeTruthy();
  });

  it("draws synthetic edge, queue and upstream bars in the waterfall, not in the flamegraph", async () => {
    const r = renderRoute(`${BASE}/requests/${REQ}?view=waterfall`, { api: edgeApi() });
    const tree = await r.findByRole("tree", { name: t("otel.waterfall") });
    for (const name of ["railway.edge us-west2", "edge.queue", "edge.upstream"])
      expect(within(tree).getByText(name)).toBeTruthy();
    fireEvent.click(r.getByRole("button", { name: t("reqtrace.flamegraph") }));
    const flame = await r.findByRole("listbox", { name: t("reqtrace.flamegraph") });
    expect(within(flame).queryByRole("option", { name: /^edge\./ })).toBeNull();
  });

  it("draws Railway's real spans instead of the synthetic bars", async () => {
    const r = renderRoute(`${BASE}/requests/req_01jf8y7c2kq7w3v9b5n6t0r2ab?view=waterfall`, {
      api: edgeApi(),
    });
    const tree = await r.findByRole("tree", { name: t("otel.waterfall") });
    expect(within(tree).getByText("railway-edge us-west2")).toBeTruthy();
    expect(within(tree).queryByText("edge.upstream")).toBeNull();
  });

  it("opens an edge-only request as its HTTP log", async () => {
    const r = renderRoute(`${BASE}/requests/Xq1Lz9TpRmKc2bN7wE4dYg`, { api: edgeApi() });
    const edge = await r.findByRole("region", { name: t("reqtrace.edge.title") });
    expect(within(edge).getByText(/Connection refused/, { selector: "p" })).toBeTruthy();
    expect(r.getAllByText(t("reqtrace.edge.only")).length).toBeGreaterThan(0);
    expect(r.api.calls.find((c) => c.name === "railway_edge.http_log")?.input).toMatchObject({
      env_id: "env_production",
      id: "Xq1Lz9TpRmKc2bN7wE4dYg",
    });
  });

  it("filters by edge region and replica, and lists edge-only requests from railway_edge.list", async () => {
    const r = renderRoute(`${BASE}/requests?edge_region=us-west2&replica_region=us-west2`, {
      api: edgeApi(),
    });
    await r.findByRole("table", { name: t("reqtrace.title") });
    expect(
      r.api.calls.find((c) => c.name === "request_traces.list")?.input as OpInput,
    ).toMatchObject({ edge_region: "us-west2", replica_region: "us-west2" });
    expect(await r.findByRole("button", { name: t("reqtrace.edge.only") })).toBeTruthy();

    const only = renderRoute(`${BASE}/requests?edge_only=1&edge_status=5`, { api: edgeApi() });
    const grid = await only.findByRole("table", { name: t("reqtrace.edge.logs") });
    await waitFor(() => expect(within(grid).getByText("/i/v1/batch")).toBeTruthy());
    const input = only.api.calls.find(
      (c) => c.name === "railway_edge.list" && (c.input as OpInput).edge_only,
    )?.input as OpInput;
    expect(input).toMatchObject({ env_id: "env_production", edge_only: true, status_class: 5 });
    expect(only.api.calls.some((c) => c.name === "request_traces.list")).toBe(false);
  });

  it("drops the trace-only filters on entering edge mode, and no per-row Edge only chip", async () => {
    const r = renderRoute(`${BASE}/requests?errors=1&type=api&edge_only=1&edge_region=us-west2`, {
      api: edgeApi(),
    });
    const grid = await r.findByRole("table", { name: t("reqtrace.edge.logs") });
    await waitFor(() =>
      expect(r.router.state.location.search).toEqual({ edge_only: 1, edge_region: "us-west2" }),
    );
    await waitFor(() => expect(within(grid).getAllByRole("row").length).toBeGreaterThan(1));
    expect(within(grid).queryByText(t("reqtrace.edge.only"))).toBeNull();
  });

  it("hides the edge filters when nothing came through an edge", async () => {
    const r = renderRoute(`${BASE}/requests`, { api: api() });
    await r.findByRole("table", { name: t("reqtrace.title") });
    expect(r.queryByRole("button", { name: t("reqtrace.edge.only") })).toBeNull();
  });
});

describe("Cloudflare (28 §13-§14, #584)", () => {
  // the harness' mock server answers HTTP; vitest's mock API wants the app's ApiError
  const orNotFound = (name: string) => (i: OpInput) => {
    try {
      return call(cloudflareOps[name], i);
    } catch {
      throw new ApiError(404, "not_found", "nothing stored");
    }
  };
  const cfApi = (over: Ops = {}) =>
    api({
      ...cloudflareOps,
      "request_traces.get": orNotFound("request_traces.get"),
      "cloudflare_edge.http_log": orNotFound("cloudflare_edge.http_log"),
      ...over,
    });
  const edgeOf = (r: ReturnType<typeof renderRoute>) =>
    r.findByRole("region", { name: t("reqtrace.edge.title") });

  it("shows the Edge section: data center, ray id, statuses, cache and the Worker's run", async () => {
    const r = renderRoute(`${BASE}/requests/${REQ_WORKER}`, { api: cfApi() });
    const edge = await edgeOf(r);
    for (const label of [
      "reqtrace.cf.colo",
      "reqtrace.cf.ray",
      "reqtrace.cf.origin_status",
      "reqtrace.cache",
      "reqtrace.cf.outcome",
      "reqtrace.cf.cpu",
      "reqtrace.cf.wall",
    ] as const)
      expect(within(edge).getByText(t(label))).toBeTruthy();
    expect(within(edge).getByText("checkout-api")).toBeTruthy();
    expect(within(edge).getByText(/8f3a1c2d4e5f6071-FRA/)).toBeTruthy();
    const open = within(edge).getByRole("link", { name: t("reqtrace.cf.open") });
    expect(open.getAttribute("href")).toMatch(/^https:\/\/dash\.cloudflare\.com\/\?to=/);
    // no Railway facts
    expect(within(edge).queryByText(t("reqtrace.edge.replica"))).toBeNull();
  });

  it("draws the Worker's spans, else a synthetic bar from the HTTP row", async () => {
    const real = renderRoute(`${BASE}/requests/${REQ_WORKER}?view=waterfall`, { api: cfApi() });
    const tree = await real.findByRole("tree", { name: t("otel.waterfall") });
    expect(within(tree).getByText("fetch ket.example.com")).toBeTruthy();
    expect(within(tree).queryByText("cloudflare.edge FRA")).toBeNull();
    real.unmount();

    const drawn = renderRoute(`${BASE}/requests/${REQ_CF}?view=waterfall`, { api: cfApi() });
    const bars = await drawn.findByRole("tree", { name: t("otel.waterfall") });
    expect(within(bars).getByText("cloudflare.edge FRA")).toBeTruthy();
    expect(within(bars).queryByText("edge.queue")).toBeNull();
  });

  it("reads the Worker's log lines by trace id and by each ray id", async () => {
    const r = renderRoute(`${BASE}/requests/${REQ_WORKER}?view=logs`, { api: cfApi() });
    expect(await r.findByText(/checkout started cart=/)).toBeTruthy();
    const reads = r.api.calls
      .filter((c) => c.name === "otel_logs.search")
      .map((c) => c.input as { trace_id?: string; attributes?: { key: string; value: string }[] });
    expect(reads.filter((i) => i.trace_id).length).toBe(1);
    expect(reads.flatMap((i) => i.attributes ?? []).map((a) => a.value)).toEqual([
      "8f3a1c2d4e5f6071",
      "8f3a1c2b99aa0b1c",
    ]);
  });

  it("reads the log lines of the parent ray the HTTP row names", async () => {
    const parent = "8f3a1c2b99aa0b1d";
    const d = structuredClone(workerDetail) as unknown as RequestTraceDetail;
    const cf = d.edge?.http_log?.cloudflare;
    if (cf) cf.parent_ray_id = parent;
    const r = renderRoute(`${BASE}/requests/${REQ_WORKER}?view=logs`, {
      api: cfApi({ "request_traces.get": d }),
    });
    await r.findByText(/checkout started cart=/);
    const rays = r.api.calls
      .filter((c) => c.name === "otel_logs.search")
      .flatMap((c) => (c.input as { attributes?: { value: string }[] }).attributes ?? []);
    expect(rays.map((a) => a.value)).toContain(parent);
  });

  it("offers Open, the trace id and the request id on every row, the ray id on Cloudflare's", async () => {
    const labels = async (ops: Ops) => {
      const r = renderRoute(`${BASE}/requests`, { api: cfApi(ops) });
      const table = await r.findByRole("table", { name: t("reqtrace.title") });
      const row = await waitFor(() => {
        const el = table.querySelector("tr[data-row]");
        if (!el) throw new Error("no row yet");
        return el;
      });
      fireEvent.contextMenu(row);
      const menu = await r.findByRole("menu");
      const names = within(menu)
        .getAllByRole("menuitem")
        .map((m) => m.textContent ?? "");
      r.unmount();
      return names.join("|");
    };
    const list = (edge: object) => ({
      "request_traces.list": { requests: [{ ...workerDetail.trace, ...edge }], next: null },
    });
    const cf = await labels(list({}));
    for (const k of [
      "menu.open",
      "reqtrace.copy_trace",
      "reqtrace.cf.copy_ray",
      "menu.copy_id",
    ] as const)
      expect(cf).toContain(t(k));
    const direct = await labels(list({ edge_kind: null, edge_request_id: null }));
    expect(direct).toContain(t("reqtrace.copy_trace"));
    expect(direct).not.toContain(t("reqtrace.cf.copy_ray"));
  });

  it("says what to turn on when no HTTP row arrived", async () => {
    const r = renderRoute(`${BASE}/requests/${REQ_CF_NOLOG}`, { api: cfApi() });
    expect(await r.findByText(t("reqtrace.cf.unavailable"))).toBeTruthy();
  });

  it("opens a blocked request from the ray link, with the action and the rule", async () => {
    const r = renderRoute(`${BASE}/requests?edge=${RAY_BLOCKED}`, { api: cfApi() });
    const edge = await edgeOf(r);
    expect(r.router.state.location.pathname).toBe(`${BASE}/requests/${RAY_BLOCKED}`);
    expect(within(edge).getAllByText(/Block scanners on the AI proxy/).length).toBeGreaterThan(0);
    expect(r.api.calls.some((c) => c.name === "railway_edge.http_log")).toBe(false);
  });

  it("filters by the edge's kind, in both lists", async () => {
    const r = renderRoute(`${BASE}/requests?edge_kind=cloudflare`, { api: cfApi() });
    await r.findByRole("table", { name: t("reqtrace.title") });
    const kept = r.api.calls.find((c) => c.name === "request_traces.list")?.input;
    expect(kept).toMatchObject({ edge_kind: "cloudflare" });
    r.unmount();

    const only = renderRoute(`${BASE}/requests?edge_only=1&edge_kind=cloudflare`, { api: cfApi() });
    const grid = await only.findByRole("table", { name: t("reqtrace.edge.logs") });
    await waitFor(() => expect(within(grid).getAllByRole("row").length).toBe(3));
  });

  it("a trace marks the Worker's spans and links to the kept request of the same trace id", async () => {
    const r = renderRoute(`${BASE}/traces/4bf92f3577b34da6a3ce929d0e0e4736`, {
      api: api({ ...otelOps, ...cloudflareTraceOps }),
    });
    const link = await r.findByRole("link", { name: t("reqtrace.trace_link") });
    expect(link.getAttribute("href")).toContain(`/requests/${REQ_WORKER}`);
    expect(r.getAllByText("Cloudflare").length).toBeGreaterThan(0);
  });
});

describe("request settings", () => {
  it("offers the variables, underlines compile errors and tests against stored requests", async () => {
    const r = renderRoute(`${BASE}/requests/settings`, {
      api: api({
        "request_trace_settings.test": (i: OpInput) =>
          i.samples
            ? {
                expression: i.expression,
                error: String(i.expression).includes("==")
                  ? null
                  : { line: 1, col: 14, message: "unexpected token", hint: null },
                matches: 0,
                results: [],
              }
            : call(requestOps["request_trace_settings.test"], i),
      }),
    });
    const editor = (await r.findByRole("textbox", {
      name: t("reqtrace.expression"),
    })) as HTMLTextAreaElement;
    await waitFor(() => expect(Number(editor.dataset.completions)).toBeGreaterThan(5));
    fireEvent.change(editor, { target: { value: "request.type ~ 1" } });
    await waitFor(() => expect(JSON.parse(editor.dataset.markers ?? "[]")).toHaveLength(1), {
      timeout: 2000,
    });
    const saveExpr = r.getByRole("button", { name: t("reqtrace.save_expression") });
    expect(saveExpr.hasAttribute("disabled")).toBe(true);

    fireEvent.change(editor, { target: { value: 'request.type == "ai"' } });
    await r.user.click(r.getByRole("button", { name: t("reqtrace.test") }));
    expect(await r.findByText(/recent requests match/)).toBeTruthy();
    const testCall = r.api.calls
      .filter((c) => c.name === "request_trace_settings.test" && !(c.input as OpInput).samples)
      .at(-1);
    expect(testCall?.input).toEqual({
      env_id: "env_production",
      expression: 'request.type == "ai"',
      limit: 50,
    });
  });

  it("saves the capture switches as one capture object", async () => {
    const r = renderRoute(`${BASE}/requests/settings`, {
      api: api({ "request_trace_settings.update": (i: OpInput) => i }),
    });
    const logs = await r.findByRole("switch", { name: t("reqtrace.set.script_logs") });
    await r.user.click(logs);
    const form = logs.closest("form") as HTMLFormElement;
    await r.user.click(within(form).getByRole("button", { name: t("common.save") }));
    await waitFor(() =>
      expect(r.api.calls.find((c) => c.name === "request_trace_settings.update")?.input).toEqual({
        env_id: "env_production",
        capture: { db_statements: true, script_logs: false },
      }),
    );
  });
});

describe("reverse links", () => {
  const ai = (over: Ops) =>
    api({ ...(aiObsOps as Ops), ...over }, [...PERMS, "ai:write", "pii:read"]);

  it("the AI request page links to its kept request trace", async () => {
    const id = REQUESTS[0].id;
    const r = renderRoute(`${BASE}/ai/requests/${id}`, {
      api: ai({
        "request_traces.get": (i: OpInput) => ({
          ...(requestOps["request_traces.get"] as object),
          trace: { request_id: String(i.id).replace(/^air_/, "req_") },
        }),
      }),
    });
    const link = await r.findByRole("link", { name: t("reqtrace.trace_link") });
    expect(link.getAttribute("href")).toBe(`${BASE}/requests/${id.replace(/^air_/, "req_")}`);
    expect(r.api.calls.find((c) => c.name === "request_traces.get")?.input).toMatchObject({
      id,
      format: "tree",
    });
  });

  it("shows nothing when the request was not kept", async () => {
    const r = renderRoute(`${BASE}/ai/requests/${REQUESTS[0].id}`, {
      api: ai({
        "request_traces.get": () => {
          throw new ApiError(404, "not_found", "request trace not found");
        },
      }),
    });
    await r.findByRole("heading", { level: 1, name: REQUESTS[0].requested_model });
    await waitFor(() =>
      expect(r.api.calls.some((c) => c.name === "request_traces.get")).toBe(true),
    );
    expect(r.queryByRole("link", { name: t("reqtrace.trace_link") })).toBeNull();
  });
});
