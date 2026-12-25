// Screenshot fixtures of request analysis (13 §19, #259): the kept requests list, a slow AI request's flamegraph and
// waterfall with its span drawer, the settings tab with the keep expression and a test run, and the instance pages; behind
// Railway's edge (27 §11, #568): the Edge section (synthetic and real edge spans, mismatched statuses, a missing log),
// an edge-only request, the list with replica and region filters and the edge log list.
// Deterministic, realistic data keyed by Op name, spread into SHOTS by shots.manifest.ts.
import { mockError } from "@ket/api/mock";
import type { Fixture, Shot } from "./shots.manifest";

const NOW = Math.floor(Date.now() / 60_000) * 60_000;
const ago = (ms: number) => new Date(NOW - ms).toISOString();
const REQ = "req_01jf8x2m4kq7w3v9b5n6t0r1yz";
const AIR = "air_01jf8x2m4kq7w3v9b5n6t0r1yz";
const INV = "inv_01jf8x2m5c0d1e2f3g4h5j6k7m";
const SCR = "scr_01h455vb4pex5vsknk084sn02s";
const TRACE = "0193a1b2c3d4e5f60718293a4b5c6d7e";

type Seed = [
  id: string,
  parent: string | null,
  name: string,
  start: number,
  end: number,
  extra?: Record<string, unknown>,
];

const post = { phase: "post_response" };
const cached = { cached: true };
const SEEDS: Seed[] = [
  ["s00", null, "POST /ai/v1/chat/completions", 0, 4_215_100, { kind: "server" }],
  ["s01", "s00", "ket.route", 40, 380],
  ["s02", "s00", "ai.auth", 400, 1_150],
  ["s03", "s00", "ai.handle", 1_200, 4_212_400, { link: ["ai_request", AIR] }],
  ["s04", "s03", "ai.parse", 1_250, 1_900],
  ["s05", "s03", "ai.route", 1_950, 9_800],
  ["s06", "s05", "ai.hooks.check", 2_000, 2_060],
  ["s07", "s05", "ai.route.resolve", 2_100, 2_600],
  ["s08", "s05", "ai.route.rules", 2_650, 4_900],
  ["s09", "s08", "kex.compile", 2_700, 2_760, cached],
  ["s10", "s08", "kex.vars", 2_800, 4_300],
  ["s11", "s08", "kex.eval", 4_350, 4_820],
  ["s12", "s05", "ai.route.hook", 5_000, 9_200],
  ["s13", "s12", "script.resolve", 5_050, 5_400, cached],
  [
    "s14",
    "s12",
    "script smart-router ai.onRequest.initialPickModel",
    5_450,
    9_150,
    { link: ["script_invocation", INV, SCR] },
  ],
  ["s15", "s14", "script.isolate", 5_500, 6_300],
  ["s16", "s14", "script.invoke", 6_350, 8_700],
  ["s17", "s16", "bridge connectors.query", 6_600, 8_200],
  ["s18", "s17", "connector.checkout", 6_620, 6_900],
  ["s19", "s17", "connector.query", 6_950, 8_150, { kind: "client" }],
  ["s20", "s14", "script.result", 8_750, 8_900],
  ["s21", "s14", "script.validate", 8_920, 9_100],
  ["s22", "s05", "ai.route.targets", 9_250, 9_750],
  ["s23", "s03", "ai.budgets", 9_900, 10_400],
  ["s24", "s03", "ai.cache", 10_450, 10_700],
  ["s25", "s03", "ai.credentials", 10_800, 11_600, cached],
  ["s26", "s03", "ai.upstream", 11_700, 4_205_000, { kind: "client" }],
  ["s27", "s26", "net.connect", 11_750, 48_000, { kind: "client" }],
  ["s28", "s26", "http.send", 48_100, 49_500],
  ["s29", "s26", "http.ttfb", 49_600, 612_000],
  [
    "s30",
    "s26",
    "ai.stream",
    612_000,
    4_190_000,
    { aggregate: { count: 412, total_us: 3_570_000, max_us: 84_000 } },
  ],
  [
    "s31",
    "s26",
    "ai.forward",
    612_200,
    4_190_300,
    { aggregate: { count: 412, total_us: 61_400, max_us: 900 } },
  ],
  ["s32", "s26", "ai.observe", 4_190_400, 4_204_600, post],
  ["s33", "s03", "ai.cleanup", 4_205_100, 4_212_000, post],
  ["s34", "s00", "trace.decide", 4_212_500, 4_212_900, post],
  ["s35", "s00", "trace.collect", 4_213_000, 4_214_100, post],
  ["s36", "s00", "trace.write", 4_214_200, 4_215_000, post],
];

const RESPONSE_END = 4_190_350;

const spans = SEEDS.map(([id, parent, name, start, end, x = {}]) => {
  const link = x.link as string[] | undefined;
  return {
    span_id: `9f8e7d6c5b4a39${id.slice(1)}`,
    parent_span_id: parent ? `9f8e7d6c5b4a39${parent.slice(1)}` : null,
    name,
    kind: (x.kind as string) ?? "internal",
    status: "ok",
    status_message: null,
    start_us: start,
    duration_us: end - start,
    cached: !!x.cached,
    phase: (x.phase as string) ?? "pre_response",
    aggregate: x.aggregate ?? null,
    attributes: {
      ...(id === "s00" && {
        "http.request.method": "POST",
        "http.route": "/ai/v1/chat/completions",
        "http.response.status_code": 200,
        "user_agent.original": "openai-node/4.77.0",
      }),
      ...(id === "s19" && {
        "db.system.name": "postgresql",
        "db.query.text": "SELECT tier FROM accounts WHERE id = ?",
        "db.response.returned_rows": 1,
      }),
      // the shard owner of the profile is another replica (27 §15)
      ...(id === "s10" && {
        "ket.node": "ket@10.250.0.7",
        "ket.replica_id": "0f1e2d3c-4b5a-4968-8776-655443322110",
        "ket.replica_region": "us-west2",
      }),
      ...(id === "s26" && { "gen_ai.request.model": "claude-sonnet-4-5", "ket.attempt": 1 }),
      ...(id === "s27" && { "server.address": "api.anthropic.com", "net.reused": false }),
      ...(x.aggregate ? { "ket.bytes": 48_211 } : {}),
      ...(link && {
        "ket.link.kind": link[0],
        "ket.link.id": link[1],
        ...(link[2] && { "ket.link.parent": link[2] }),
      }),
    },
    events:
      id === "s00"
        ? [
            { name: "first_byte", offset_us: 612_000, attributes: {} },
            { name: "response.end", offset_us: RESPONSE_END, attributes: {} },
          ]
        : id === "s30"
          ? [{ name: "first_token", offset_us: 0, attributes: {} }]
          : [],
    links: [],
  };
});

const summary = (over: Record<string, unknown> = {}) => ({
  request_id: REQ,
  env_id: "env_production",
  ts: ago(42_000),
  trace_id: TRACE,
  root_span_id: "9f8e7d6c5b4a3900",
  client_request_id: null,
  type: "ai",
  route: "/ai/v1/chat/completions",
  method: "POST",
  op: null,
  listener: "public",
  status: 200,
  error_code: null,
  duration_us: RESPONSE_END,
  ttfb_us: 612_000,
  post_us: 24_750,
  bytes_in: 1_830,
  bytes_out: 48_211,
  ip: null,
  country: "IT",
  region: "Lombardy",
  city: "Milan",
  asn: null,
  user_agent: "openai-node/4.77.0",
  user_id: "usr_01jada",
  distinct_id: null,
  key_id: "key_01h455vb4pex5vsknk084sn02r",
  member_id: null,
  ai_request_id: AIR,
  model: "smart",
  alias: "smart",
  provider: "anthropic",
  ai_cache: "miss",
  script_ids: [SCR],
  invocation_ids: [INV],
  cache_hits: ["kex", "vault", "bundle"],
  link_kinds: ["ai_request", "script_invocation", "customer_trace"],
  span_count: spans.length,
  error_count: 0,
  keep_reason: "slow",
  source: "ai_proxy",
  partial: false,
  node: "ket@app-1",
  ket_version: "1.0.0",
  retention_days: 7,
  ...over,
});

const detail = {
  trace: summary(),
  links: [
    { kind: "ai_request", id: AIR, parent: null, href: `/ai/requests/${AIR}` },
    {
      kind: "script_invocation",
      id: INV,
      parent: SCR,
      href: `/scripts/${SCR}/invocations?inv=${INV}`,
    },
    { kind: "customer_trace", id: TRACE, parent: null, href: `/traces/${TRACE}` },
  ],
  customer_parent: {
    span_id: "9c41e07a2b6d5f13",
    name: "POST /api/checkout",
    service: "storefront",
    kind: "client",
    status: "ok",
    duration_us: 1_912_400,
    start_us: -3_200,
    attributes: { "http.request.method": "POST", "server.address": "ket.acme.dev" },
    source: "tempo",
  },
  spans,
  invocations: [
    {
      inv_id: INV,
      script_id: SCR,
      hook: "ai.onRequest.initialPickModel",
      hook_class: "sync",
      status: "ok",
      ts: ago(42_000),
      wall_us: 3_700,
      follow_up: false,
    },
    {
      inv_id: "inv_01jf8x2m9q3r4s5t6v7w8x9y0z",
      script_id: "scr_01h455vb4pex5vsknk084sn03a",
      hook: "ai.conversation.newMessage.background",
      hook_class: "background",
      status: "ok",
      ts: ago(37_000),
      wall_us: 182_400,
      follow_up: true,
    },
    {
      inv_id: "inv_01jf8x2mb7c8d9e0f1g2h3j4k5",
      script_id: "scr_01h455vb4pex5vsknk084sn03b",
      hook: "ai.onResponse.durable",
      hook_class: "durable",
      status: "error",
      ts: ago(36_000),
      wall_us: 1_204_000,
      follow_up: true,
    },
  ],
  tree: null,
};

// [type, method, route, status, duration ms, ttfb ms, model, user, error, keep, op]
type Row = [
  string,
  string,
  string,
  number,
  number,
  number,
  string?,
  string?,
  string?,
  string?,
  string?,
];
const ROWS: Row[] = [
  [
    "ai",
    "POST",
    "/ai/v1/chat/completions",
    200,
    4190,
    612,
    "smart",
    "usr_01jada",
    undefined,
    "slow",
  ],
  [
    "api",
    "POST",
    "/api/v1/environments/{env_id}/flags/{key}",
    502,
    3120,
    3118,
    undefined,
    undefined,
    "unavailable",
    "error",
    "flags.update",
  ],
  ["ingest", "POST", "/i/v1/batch", 200, 6.4, 6.1, undefined, undefined, undefined, "sampled"],
  [
    "flags",
    "POST",
    "/f/v1/evaluate",
    200,
    2.1,
    2.0,
    undefined,
    "usr_01jbeta",
    undefined,
    "sampled",
  ],
  ["ai", "POST", "/ai/v1/messages", 429, 38, 37, "fast", "usr_01jcarl", "rate_limited", "error"],
  [
    "mcp",
    "POST",
    "/mcp",
    200,
    214,
    210,
    undefined,
    undefined,
    undefined,
    "forced",
    "insights.query",
  ],
  [
    "ofrep",
    "POST",
    "/ofrep/v1/evaluate/flags",
    200,
    1.4,
    1.3,
    undefined,
    undefined,
    undefined,
    "sampled",
  ],
  [
    "webhook",
    "POST",
    "/i/v1/hooks/{hook_id}",
    500,
    88,
    87,
    undefined,
    undefined,
    "script_error",
    "error",
  ],
  [
    "ai",
    "POST",
    "/ai/v1/chat/completions",
    200,
    9840,
    1220,
    "claude-opus-4-1",
    "usr_01jdora",
    undefined,
    "slow",
  ],
  ["computed", "GET", "/c/v1/{key}", 200, 12, 11, undefined, "usr_01jada", undefined, "sampled"],
  [
    "git",
    "POST",
    "/git/{repo}/git-receive-pack",
    200,
    1840,
    1830,
    undefined,
    undefined,
    undefined,
    "slow",
  ],
  [
    "api",
    "GET",
    "/api/v1/environments/{env_id}/insights/{id}/run",
    200,
    640,
    638,
    undefined,
    undefined,
    undefined,
    "sampled",
    "insights.run",
  ],
];

const rows = ROWS.map(([type, method, route, status, ms, ttfb, model, user, err, keep, op], i) =>
  i === 0
    ? summary()
    : summary({
        request_id: `req_01jf8x${(0x2a91 + i * 0x377).toString(36)}m4kq7w3v9b5n6t${String(i).padStart(2, "0")}`,
        ts: ago(42_000 + i * 53_000),
        type,
        method,
        route,
        status,
        op: op ?? null,
        duration_us: ms * 1000,
        ttfb_us: ttfb * 1000,
        post_us: type === "ingest" ? 1_400 : 0,
        model: model ?? null,
        provider: model
          ? model.startsWith("claude") || model === "smart"
            ? "anthropic"
            : "openai"
          : null,
        alias: model ?? null,
        user_id: user ?? null,
        error_code: err ?? null,
        keep_reason: keep ?? "sampled",
        source: type === "ai" ? "ai_proxy" : "other",
        error_count: status >= 500 ? 1 : 0,
        span_count: 6 + ((i * 7) % 30),
        ai_request_id: type === "ai" ? `air_01jf8x${i}m4kq7w3v9b5n6t0r1yz` : null,
        script_ids: [],
        invocation_ids: [],
        link_kinds: type === "ai" ? ["ai_request"] : [],
      }),
);

const VARIABLES = [
  [
    "request.type",
    "string",
    "ingest, flags, ofrep, computed, ai, api, mcp, git, otlp, webhook, objects, oauth, other",
  ],
  ["request.route", "string", "route template"],
  ["request.method", "string", "HTTP method"],
  ["request.op", "string", "Op name of an API or MCP call"],
  ["request.hour", "number", "0-23 (UTC)"],
  ["response.status", "number", "HTTP status"],
  ["response.duration_ms", "number", "start to the last byte to the client"],
  ["response.ttfb_ms", "number", "start to the first byte"],
  ["geo.country", "string", "ISO country code"],
  ["auth.kind", "string", "pk, sk, pat, sat, vk, session, oauth, none"],
  ["ai.model", "string", "requested model"],
  ["ai.provider", "string", "provider slug"],
  ["scripts.ids", "list", "scr_ ids that ran on the request path"],
  ["cache.hits", "list", "caches that answered"],
].map(([name, type, description]) => ({ name, type, description }));

const EXPR =
  'request.type == "ai" && response.duration_ms > 3000\n|| geo.country in ["IT", "DE"] && request.hour >= 9';

const settingsView = (over: Record<string, unknown> = {}) => ({
  scope: "env",
  env_id: "env_production",
  settings: {
    enabled: true,
    percent: 5,
    expression: EXPR,
    ttl_days: 7,
    always_keep_errors: true,
    slow_ms: 3000,
    record_ratio: 1,
    max_per_s: 20,
    max_spans: 512,
    capture: { db_statements: true, script_logs: true },
  },
  overrides: ["percent", "expression", "slow_ms"],
  expression_error: null,
  expression_disabled_until: null,
  node: { traces: true, max_per_s: 200 },
  ...over,
});

const test = (input: Record<string, unknown>) =>
  Array.isArray(input.samples)
    ? {
        expression: input.expression,
        error: null,
        matches: 1,
        results: [{ index: 0, request_id: null, match: true, values: null, error: null }],
      }
    : {
        expression: input.expression,
        error: null,
        matches: 3,
        results: rows.slice(0, 8).map((r, i) => ({
          index: i,
          request_id: r.request_id,
          match: r.type === "ai" && r.duration_us > 3_000_000 ? true : i === 1,
          values: {
            "request.type": r.type,
            "response.duration_ms": Math.round(r.duration_us / 1000),
            "geo.country": r.country,
            "request.hour": 10,
          },
          error: null,
        })),
      };

const instanceRow = (i: number, over: Record<string, unknown>) =>
  summary({
    request_id: `req_01jf9a${(0x51c3 + i * 0x2d1).toString(36)}h2kq7w3v9b5n6t${String(i).padStart(2, "0")}`,
    env_id: null,
    ts: ago(65_000 + i * 140_000),
    model: null,
    alias: null,
    provider: null,
    ai_cache: null,
    ai_request_id: null,
    user_id: null,
    key_id: null,
    script_ids: [],
    invocation_ids: [],
    link_kinds: [],
    cache_hits: [],
    ...over,
  });

const instanceRows = [
  instanceRow(0, {
    type: "oauth",
    method: "POST",
    route: "/oauth/token",
    status: 502,
    error_code: "unavailable",
    keep_reason: "error",
    duration_us: 2_410_000,
    ttfb_us: 2_409_000,
    error_count: 1,
    span_count: 9,
  }),
  instanceRow(1, {
    type: "other",
    method: "POST",
    route: "/api/v1/sessions",
    status: 200,
    keep_reason: "slow",
    duration_us: 812_000,
    ttfb_us: 810_000,
    span_count: 14,
  }),
  instanceRow(2, {
    type: "api",
    method: "GET",
    route: "/api/v1/openapi.json",
    status: 200,
    keep_reason: "forced",
    duration_us: 42_000,
    ttfb_us: 9_000,
    span_count: 4,
  }),
  instanceRow(3, {
    type: "other",
    method: "GET",
    route: "/api/v1/me",
    status: 401,
    error_code: "unauthenticated",
    keep_reason: "error",
    duration_us: 3_100,
    ttfb_us: 3_000,
    span_count: 5,
  }),
];

const instanceDetail = {
  trace: instanceRows[0],
  links: [],
  spans: [
    ["t0", null, "POST /oauth/token", 0, 2_410_200, { kind: "server", status: "error" }],
    ["t1", "t0", "ket.route", 30, 210],
    ["t2", "t0", "oauth.token", 260, 2_409_800, { status: "error" }],
    ["t3", "t2", "db.query", 300, 1_900, { kind: "client" }],
    ["t4", "t2", "oauth.upstream", 2_000, 2_409_500, { kind: "client", status: "error" }],
    ["t5", "t4", "net.connect", 2_050, 2_408_900, { kind: "client", status: "error" }],
    ["t6", "t0", "trace.decide", 2_409_900, 2_410_050, post],
  ].map(([id, parent, name, start, end, x = {}]) => {
    const o = x as Record<string, unknown>;
    return {
      span_id: `7a6b5c4d3e2f10${String(id).slice(1).padStart(2, "0")}`,
      parent_span_id: parent ? `7a6b5c4d3e2f10${String(parent).slice(1).padStart(2, "0")}` : null,
      name,
      kind: (o.kind as string) ?? "internal",
      status: (o.status as string) ?? "ok",
      status_message: o.status ? "connect timeout after 2400 ms (idp.example.com:443)" : null,
      start_us: start,
      duration_us: (end as number) - (start as number),
      cached: false,
      phase: (o.phase as string) ?? "pre_response",
      aggregate: null,
      attributes: { "server.address": "idp.example.com" },
      events: [],
      links: [],
    };
  }),
  invocations: [],
  tree: null,
};

export const requestOps: Record<string, Fixture> = {
  "request_traces.list": { requests: rows, next: null },
  "request_traces.get": detail,
  "request_trace_settings.get": settingsView(),
  "request_trace_settings.variables": { variables: VARIABLES },
  "request_trace_settings.test": test,
  "request_traces.list_instance": { requests: instanceRows, next: null },
  "request_traces.get_instance": instanceDetail,
  "integrations.list": {
    integrations: [
      {
        id: "int_01jfexporttempo00000000000",
        name: "Grafana Tempo",
        kind: "otlp",
        enabled: true,
        overridden_by: null,
        provides: ["telemetry_sink"],
      },
      {
        id: "int_01jfexportzipkin0000000000",
        name: "zipkin-prod",
        kind: "zipkin",
        enabled: true,
        overridden_by: null,
        provides: ["telemetry_sink"],
      },
      {
        id: "int_01jfexportdatadog000000000",
        name: "Datadog (OTLP intake)",
        kind: "otlp",
        enabled: true,
        overridden_by: null,
        provides: ["telemetry_sink"],
      },
    ],
    next: null,
  },
  "request_trace_settings.get_instance": settingsView({
    scope: "instance",
    env_id: null,
    settings: { ...settingsView().settings, percent: 0, expression: "", slow_ms: 1000 },
    overrides: ["slow_ms"],
  }),
};

// --- Railway's edge (27 §11, #568) ------------------------------------------------------------------------------

const REPLICAS = [
  ["4f6a0b1c-2d3e-4f50-8a1b-2c3d4e5f6a7b", "us-west2"],
  ["8c1d2e3f-4a5b-4c6d-9e7f-0a1b2c3d4e5f", "us-west2"],
  ["b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e", "europe-west4-drams3a"],
] as const;
const DEP = "9b8c7d6e-5f40-4a1b-9c2d-3e4f5a6b7c8d";
const SVC = "5d7e9f1a-2b3c-4d5e-8f60-718293a4b5c6";
const CONSOLE = `https://railway.com/project/8b2f6c1e-4d0a-4b7e-9a51-3f1c2d9e7a10/service/${SVC}?environmentId=c3e1a9f0-7b2d-4c5e-8f16-2a9d0b4e6c71`;
const EDGE_ID = "Rk3xvBq2SmyQ0aZ1L5cJtw";
const ONLY_ID = "Xq1Lz9TpRmKc2bN7wE4dYg";
const REQ_REAL = "req_01jf8y7c2kq7w3v9b5n6t0r2ab";
const REQ_MISMATCH = "req_01jf8y7c2kq7w3v9b5n6t0r3cd";
const REQ_NOLOG = "req_01jf8y7c2kq7w3v9b5n6t0r4ef";

const edgeOf = (i: number) => ({
  edge_kind: "railway",
  edge_request_id: i === 0 ? EDGE_ID : `Rk3xvBq2Smy${String(i).padStart(2, "0")}aZ1L5cJtw`,
  edge_region: REPLICAS[i % 3][1] === "us-west2" ? "us-west2" : "europe-west4",
  edge_queue_us: [1_850, 420, 96_000, 2_300][i % 4],
  replica_id: REPLICAS[i % 3][0],
  replica_region: REPLICAS[i % 3][1],
  deployment_id: DEP,
});

const edgeLog = (over: Record<string, unknown> = {}) => ({
  edge_request_id: EDGE_ID,
  edge_kind: "railway",
  cloudflare: null,
  request_id: REQ,
  ts: ago(42_000),
  service_id: SVC,
  deployment_id: DEP,
  replica_id: REPLICAS[0][0],
  method: "POST",
  path: "/ai/v1/chat/completions",
  host: "ket-production.up.railway.app",
  status: 200,
  total_ms: 4_221,
  upstream_ms: 4_192.4,
  edge_region: "us-west2",
  upstream_address: "[fd12:3456:789a::7]:8080",
  upstream_proto: "HTTP/1.1",
  downstream_proto: "HTTP/2.0",
  upstream_errors: null,
  response_details: null,
  ip: null,
  user_agent: "openai-node/4.77.0",
  rx_bytes: 1_830,
  tx_bytes: 48_211,
  edge_only: false,
  ...over,
});

const edge = (log: Record<string, unknown> | null) => ({
  source: "railway",
  available: !!log,
  http_log: log,
  spans_imported: 0,
  fetched_at: null,
  console_url: CONSOLE,
});

const edgeRows = rows.map((r, i) => ({ ...r, ...edgeOf(i) }));
const edgeTrace = { ...summary(), ...edgeOf(0) };

/** the synthetic edge: the HTTP log only, the waterfall draws the edge bars */
const edgeDetail = { ...detail, trace: edgeTrace, edge: edge(edgeLog()) };

// Railway tracing on: the customer's app called Ket through the edge; Ket's root adopted the edge's traceparent
const LEAD = 121_850;
const railwaySpan = (
  id: string,
  parent: string | null,
  name: string,
  start: number,
  end: number,
) => ({
  span_id: id,
  parent_span_id: parent,
  name,
  kind: "server",
  status: "ok",
  status_message: null,
  start_us: start,
  duration_us: end - start,
  cached: false,
  phase: "pre_response",
  aggregate: null,
  attributes: { "ket.source": "railway", "railway.edge": "us-west2" },
  events: [],
  links: [],
});
const realDetail = {
  ...detail,
  trace: { ...edgeTrace, request_id: REQ_REAL },
  edge: { ...edge(edgeLog({ request_id: REQ_REAL, total_ms: 4_340 })), spans_imported: 2 },
  spans: [
    railwaySpan("1a2b3c4d5e6f7001", null, "POST /checkout · storefront", 0, 4_402_000),
    railwaySpan(
      "1a2b3c4d5e6f7002",
      "1a2b3c4d5e6f7001",
      "railway-edge us-west2",
      118_000,
      4_458_000 - 120_000,
    ),
    ...spans.map((sp) => ({
      ...sp,
      parent_span_id: sp.parent_span_id ?? "1a2b3c4d5e6f7002",
      start_us: sp.start_us + LEAD,
      events: sp.events.map((e) => ({ ...e, offset_us: e.offset_us + LEAD })),
    })),
  ],
};

// the client got the edge's 502 while Ket answered 200: the stream was reset after the response started
const mismatchDetail = {
  ...detail,
  trace: { ...edgeTrace, request_id: REQ_MISMATCH, edge_queue_us: 96_000 },
  edge: edge(
    edgeLog({
      request_id: REQ_MISMATCH,
      status: 502,
      total_ms: 4_330,
      upstream_ms: 4_190,
      upstream_errors: "upstream_reset_after_response_started{remote_reset}",
      response_details: "upstream_reset_after_response_started{remote_reset}",
      tx_bytes: 21_904,
    }),
  ),
};

// the edge id is known (headers) but Railway's log is not indexed yet
const noLogDetail = {
  ...detail,
  trace: {
    ...edgeTrace,
    request_id: REQ_NOLOG,
    replica_id: REPLICAS[2][0],
    replica_region: REPLICAS[2][1],
  },
  edge: edge(null),
};

const onlyLog = edgeLog({
  edge_request_id: ONLY_ID,
  request_id: null,
  ts: ago(4 * 60_000),
  method: "POST",
  path: "/i/v1/batch",
  status: 502,
  total_ms: 31,
  upstream_ms: 0,
  replica_id: REPLICAS[1][0],
  upstream_address: "",
  upstream_errors:
    "upstream connect error or disconnect/reset before headers. retried and the latest reset reason: remote connection failure, transport failure reason: delayed connect error: Connection refused",
  response_details: "upstream_reset_before_response_started{remote_connection_failure}",
  user_agent: "ket-js/1.0.0",
  tx_bytes: 0,
  edge_only: true,
});

const EDGE_LOGS = [
  onlyLog,
  edgeLog({
    edge_request_id: "Xq1Lz9TpRmKc2bN7wE4dYh",
    request_id: null,
    ts: ago(4 * 60_000 + 800),
    path: "/f/v1/evaluate",
    status: 502,
    total_ms: 28,
    upstream_ms: 0,
    replica_id: REPLICAS[1][0],
    upstream_errors: "delayed connect error: Connection refused",
    edge_only: true,
  }),
  edgeLog({
    edge_request_id: "Xq1Lz9TpRmKc2bN7wE4dYi",
    request_id: null,
    ts: ago(19 * 60_000),
    method: "GET",
    path: "/c/v1/{key}",
    status: 504,
    total_ms: 15_002,
    upstream_ms: 15_000,
    edge_region: "europe-west4",
    replica_id: REPLICAS[2][0],
    upstream_errors: "upstream request timeout",
    edge_only: true,
  }),
  edgeLog({ request_id: REQ_MISMATCH, status: 502, ts: ago(95_000), edge_region: "europe-west4" }),
];

const byId: Record<string, unknown> = {
  [REQ]: edgeDetail,
  [EDGE_ID]: edgeDetail,
  [REQ_REAL]: realDetail,
  [REQ_MISMATCH]: mismatchDetail,
  [REQ_NOLOG]: noLogDetail,
};

export const edgeOps: Record<string, Fixture> = {
  ...requestOps,
  "request_traces.list": { requests: edgeRows, next: null },
  "request_traces.get": (i: Record<string, unknown>) => {
    const d = byId[String(i.id)];
    if (!d) throw mockError("not_found", "request trace not found");
    return d;
  },
  "railway_edge.list": (i: Record<string, unknown>) => ({
    logs: EDGE_LOGS.filter((l) => !i.edge_only || l.edge_only).slice(0, Number(i.limit ?? 50)),
    next: null,
  }),
  "railway_edge.http_log": (i: Record<string, unknown>) => {
    const l = EDGE_LOGS.find((x) => x.edge_request_id === i.id);
    if (!l) throw mockError("not_found", "no edge log");
    return edge(l);
  },
};

// --- Cloudflare (28 §13-§14, #584) -------------------------------------------------------------------------------

const RAY = "8f3a1c2d4e5f6071";
export const RAY_BLOCKED = "8f3a1d90bb21c7e4";
const RAY_ERROR = "8f3a1e02aa90f3d1";
export const REQ_CF = "req_01jf8z2m4kq7w3v9b5n6t0r5gh";
export const REQ_WORKER = "req_01jf8z2m4kq7w3v9b5n6t0r6jk";
const REQ_THROWN = "req_01jf8z2m4kq7w3v9b5n6t0r7mn";
export const REQ_CF_NOLOG = "req_01jf8z2m4kq7w3v9b5n6t0r8pq";
const CF_OBSERVABILITY =
  "https://dash.cloudflare.com/?to=/:account/workers-and-pages/observability";
const CF_EVENTS = "https://dash.cloudflare.com/?to=/:account/example.com/security/analytics/events";

const cfFacts = (over: Record<string, unknown> = {}) => ({
  zone: "example.com",
  parent_ray_id: null,
  cache_status: "dynamic",
  origin_status: 200,
  ttfb_ms: 655,
  tls_protocol: "TLSv1.3",
  security_action: null,
  security_source: null,
  security_rule: null,
  security_rule_id: null,
  worker_script: null,
  worker_status: null,
  worker_subrequest: false,
  worker_cpu_ms: null,
  worker_wall_ms: null,
  ...over,
});

const cfLog = (over: Record<string, unknown> = {}) =>
  edgeLog({
    edge_request_id: RAY,
    edge_kind: "cloudflare",
    cloudflare: cfFacts(),
    request_id: REQ_CF,
    ts: new Date(NOW - 42_000 - 31).toISOString(),
    service_id: null,
    deployment_id: null,
    replica_id: null,
    host: "ket.example.com",
    edge_region: "FRA",
    upstream_address: "203.0.113.7",
    upstream_proto: null,
    downstream_proto: "HTTP/2",
    total_ms: 4_262,
    upstream_ms: 4_198,
    ...over,
  });

const cfEdge = (log: Record<string, unknown> | null, over: Record<string, unknown> = {}) => ({
  source: "cloudflare",
  available: !!log,
  http_log: log,
  spans_imported: 0,
  fetched_at: null,
  console_url: CF_EVENTS,
  security: [],
  worker: null,
  ...over,
});

const cfTrace = (request_id: string, over: Record<string, unknown> = {}) => ({
  ...summary(),
  request_id,
  edge_kind: "cloudflare",
  edge_request_id: `${RAY}-FRA`,
  edge_region: "FRA",
  edge_queue_us: 0,
  replica_id: null,
  replica_region: null,
  deployment_id: null,
  ...over,
});

const own = { ...detail, customer_parent: null };
const cfDetail = { ...own, trace: cfTrace(REQ_CF), edge: cfEdge(cfLog()) };
const cfNoLogDetail = { ...own, trace: cfTrace(REQ_CF_NOLOG), edge: cfEdge(null) };

const workerSpan = (
  id: string,
  parent: string | null,
  name: string,
  start: number,
  end: number,
  over: Record<string, unknown> = {},
) => ({
  span_id: `5ec7a1b2c3d4e5${id}`,
  parent_span_id: parent && `5ec7a1b2c3d4e5${parent}`,
  name,
  kind: parent ? "client" : "server",
  status: "ok",
  status_message: null,
  start_us: start,
  duration_us: end - start,
  cached: false,
  phase: "pre_response",
  aggregate: null,
  events: [],
  links: [],
  ...over,
  attributes: {
    "ket.source": "cloudflare",
    "service.name": "checkout-api",
    "cloudflare.script_name": "checkout-api",
    "cloudflare.ray_id": RAY,
    "cloudflare.colo": "FRA",
    ...((over.attributes as object) ?? {}),
  },
});

const CF_LEAD = 24_600;
const shifted = (parent: string) =>
  spans.map((sp) => ({
    ...sp,
    parent_span_id: sp.parent_span_id ?? parent,
    start_us: sp.start_us + CF_LEAD,
    events: [
      ...sp.events.map((e) => ({ ...e, offset_us: e.offset_us + CF_LEAD })),
      ...(sp.name === "script.invoke"
        ? [
            {
              name: "log",
              offset_us: sp.start_us + CF_LEAD + 1_900,
              attributes: {
                "log.level": "info",
                "log.message": "smart-router picked claude tier=pro",
              },
            },
          ]
        : []),
    ],
  }));

// the Worker's traceparent reached Ket: its fetch span is the parent of Ket's root
export const workerDetail = {
  ...own,
  trace: cfTrace(REQ_WORKER, { client_traced: true }),
  links: [
    ...detail.links,
    {
      kind: "cloudflare_ray",
      id: "8f3a1c2b99aa0b1c",
      parent: null,
      href: "/requests?edge=8f3a1c2b99aa0b1c",
    },
  ],
  edge: cfEdge(
    cfLog({
      request_id: REQ_WORKER,
      cloudflare: cfFacts({
        worker_script: "checkout-api",
        worker_status: "ok",
        worker_subrequest: true,
      }),
    }),
    {
      console_url: CF_OBSERVABILITY,
      worker: { script: "checkout-api", outcome: "ok", cpu_ms: 7.4, wall_ms: 4_291 },
    },
  ),
  spans: [
    workerSpan("01", null, "POST /checkout", 0, 4_291_000, {
      attributes: {
        "cloudflare.outcome": "ok",
        "cloudflare.cpu_time_ms": 7.4,
        "cloudflare.wall_time_ms": 4291,
      },
    }),
    workerSpan("02", "01", "kv.get session", 1_900, 9_800, {
      attributes: { "db.system.name": "cloudflare-kv" },
    }),
    workerSpan("03", "01", "d1.query", 10_100, 18_700, {
      attributes: { "db.query.text": "SELECT * FROM carts WHERE id = ?" },
    }),
    workerSpan("04", "01", "fetch ket.example.com", 19_000, 4_262_000, {
      attributes: { "server.address": "ket.example.com" },
    }),
    ...shifted("5ec7a1b2c3d4e504"),
  ],
};

// the Worker answered with an exception after Ket's 200
const thrownDetail = {
  ...workerDetail,
  trace: cfTrace(REQ_THROWN, { client_traced: true, edge_request_id: `${RAY_ERROR}-FRA` }),
  links: detail.links,
  edge: cfEdge(
    cfLog({
      edge_request_id: RAY_ERROR,
      request_id: REQ_THROWN,
      status: 500,
      cloudflare: cfFacts({ worker_script: "checkout-api", worker_status: "exception" }),
    }),
    {
      console_url: CF_OBSERVABILITY,
      worker: { script: "checkout-api", outcome: "exception", cpu_ms: 11.2, wall_ms: 4_305 },
    },
  ),
  spans: workerDetail.spans.map((s, i) =>
    i === 0 ? { ...s, status: "error", status_message: "exception" } : s,
  ),
};

const blockedLog = cfLog({
  edge_request_id: RAY_BLOCKED,
  request_id: null,
  ts: ago(6 * 60_000),
  path: "/ai/v1/chat/completions",
  status: 403,
  total_ms: 3,
  upstream_ms: 0,
  tx_bytes: 5_210,
  user_agent: "python-requests/2.32.3",
  edge_only: true,
  cloudflare: cfFacts({
    origin_status: null,
    ttfb_ms: 3,
    cache_status: null,
    security_action: "block",
    security_source: "firewallCustom",
    security_rule: "Block scanners on the AI proxy",
    security_rule_id: "874a3e315c344b0281ab8f2f3a1d90bb",
  }),
});
const blockedEdge = cfEdge(blockedLog, {
  security: [
    {
      ts: ago(6 * 60_000),
      action: "block",
      source: "firewallCustom",
      rule_id: "874a3e315c344b0281ab8f2f3a1d90bb",
      rule: "Block scanners on the AI proxy",
    },
  ],
});
const originDownLog = cfLog({
  edge_request_id: "8f3a1f5510cd2a77",
  request_id: null,
  ts: ago(11 * 60_000),
  path: "/i/v1/batch",
  status: 522,
  edge_region: "SJC",
  total_ms: 19_204,
  upstream_ms: 0,
  upstream_errors: "no answer from the origin (522)",
  edge_only: true,
  cloudflare: cfFacts({ origin_status: null, ttfb_ms: 19_203 }),
});

const CF_LOGS = [
  blockedLog,
  originDownLog,
  ...EDGE_LOGS.slice(0, 2),
  cfLog({ edge_request_id: RAY_ERROR, request_id: REQ_THROWN, status: 500, ts: ago(13 * 60_000) }),
];

const logLine = (
  ms: number,
  severity: string,
  body: string,
  attributes: Record<string, unknown> = {},
) => ({
  ts: new Date(NOW - 42_000 + ms).toISOString(),
  severity_number: { info: 9, warn: 13, error: 17 }[severity] ?? 9,
  severity,
  body,
  event_name: null,
  service: "checkout-api",
  trace_id: null,
  span_id: null,
  scope: "cloudflare.logpush",
  attributes: { "cloudflare.ray_id": RAY, "cloudflare.script_name": "checkout-api", ...attributes },
  resource: { "service.name": "checkout-api" },
  user_id: null,
  distinct_id: null,
});
const WORKER_LOGS = [
  logLine(-24, "info", "checkout started cart=crt_9f21 items=3"),
  logLine(-12, "warn", "session cache miss, reading D1"),
  logLine(2, "info", "asking ket for the recommended upsell model=smart"),
  logLine(4_240, "info", "upsell ready in 4238 ms"),
  logLine(4_262, "error", "TypeError: Cannot read properties of undefined (reading 'price')", {
    "exception.type": "TypeError",
    "exception.stacktrace": "at renderUpsell (index.js:214:31)\n    at fetch (index.js:88:12)",
  }),
];

const cfById: Record<string, unknown> = {
  [REQ_CF]: cfDetail,
  [REQ_WORKER]: workerDetail,
  [REQ_THROWN]: thrownDetail,
  [REQ_CF_NOLOG]: cfNoLogDetail,
};
const cloudflareLog = (i: Record<string, unknown>) => {
  if (i.id === RAY_BLOCKED) return blockedEdge;
  throw mockError("not_found", "no edge log");
};

export const cloudflareOps: Record<string, Fixture> = {
  ...edgeOps,
  "request_traces.list": {
    requests: rows.map((r, i) => ({
      ...r,
      ...(i % 4 === 3
        ? edgeOf(i)
        : {
            edge_kind: "cloudflare",
            edge_request_id: `8f3a1c${(0x2d4e5f + i * 0x3a7b1).toString(16)}${String(1000 + i * 37)}-${["FRA", "MXP", "SJC"][i % 3]}`,
            edge_region: ["FRA", "MXP", "SJC"][i % 3],
            edge_queue_us: 0,
          }),
    })),
    next: null,
  },
  "request_traces.get": (i: Record<string, unknown>) => {
    const d = cfById[String(i.id)];
    if (!d) throw mockError("not_found", "request trace not found");
    return d;
  },
  "railway_edge.list": (i: Record<string, unknown>) => ({
    logs: CF_LOGS.filter(
      (l) => (!i.edge_only || l.edge_only) && (!i.edge_kind || l.edge_kind === i.edge_kind),
    ).slice(0, Number(i.limit ?? 50)),
    next: null,
  }),
  "cloudflare_edge.http_log": cloudflareLog,
  "otel_logs.search": (i: Record<string, unknown>) => ({
    logs: i.attributes ? WORKER_LOGS : [],
    next: null,
  }),
};

const p = "/acme/app/production";
const area = "requests";
const cfShots: Shot[] = [
  { name: "cloudflare-requests", route: `${p}/requests` },
  { name: "cloudflare-requests-only", route: `${p}/requests?edge_only=1&edge_kind=cloudflare` },
  {
    name: "cloudflare-request",
    route: `${p}/requests/${REQ_CF}?view=waterfall`,
    waitFor: "At the edge",
  },
  {
    name: "cloudflare-worker",
    route: `${p}/requests/${REQ_WORKER}?view=waterfall`,
    waitFor: "At the edge",
  },
  {
    name: "cloudflare-logs",
    route: `${p}/requests/${REQ_WORKER}?view=logs`,
    waitFor: "checkout started",
  },
  {
    name: "cloudflare-exception",
    route: `${p}/requests/${REQ_THROWN}?view=waterfall`,
    waitFor: "exception",
  },
  {
    name: "cloudflare-nolog",
    route: `${p}/requests/${REQ_CF_NOLOG}`,
    waitFor: "No HTTP request row",
  },
  {
    name: "cloudflare-blocked",
    route: `${p}/requests?edge=${RAY_BLOCKED}`,
    waitFor: "Cloudflare stopped",
  },
  {
    name: "cloudflare-ray-missing",
    route: `${p}/requests/8f3a1c2b99aa0b1c`,
    waitFor: "Nothing stored for this ray id",
  },
].map((s) => ({ area, ops: cloudflareOps, ...s }));

export const REQUEST_SHOTS: Shot[] = [
  { area, name: "requests", route: `${p}/requests`, ops: requestOps },
  {
    area,
    name: "requests-empty",
    route: `${p}/requests`,
    ops: { ...requestOps, "request_traces.list": { requests: [], next: null } },
  },
  { area, name: "request", route: `${p}/requests/${REQ}`, ops: requestOps },
  {
    area,
    name: "request-waterfall",
    route: `${p}/requests/${REQ}?view=waterfall`,
    ops: requestOps,
  },
  {
    area,
    name: "request-span",
    route: `${p}/requests/${REQ}`,
    ops: requestOps,
    play: async (page) => {
      await page.getByRole("option", { name: /^script smart-router/ }).click();
      await page.getByRole("dialog").first().waitFor();
    },
  },
  {
    area,
    name: "request-export",
    route: `${p}/requests/${REQ}`,
    ops: requestOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Export", exact: true }).click();
      await page.getByRole("menuitem", { name: "Send to" }).hover();
      await page.getByRole("menuitem", { name: /zipkin-prod/ }).waitFor();
    },
  },
  {
    area,
    name: "request-settings",
    route: `${p}/requests/settings`,
    ops: requestOps,
    waitFor: "Keep expression",
  },
  {
    area,
    name: "request-settings-test",
    route: `${p}/requests/settings`,
    ops: requestOps,
    waitFor: "Keep expression",
    play: async (page) => {
      await page.getByRole("button", { name: "Test" }).click();
      await page.getByText(/recent requests match/).waitFor();
    },
  },
  { area, name: "edge-requests", route: `${p}/requests`, ops: edgeOps },
  { area, name: "edge-requests-only", route: `${p}/requests?edge_only=1`, ops: edgeOps },
  {
    area,
    name: "edge-request",
    route: `${p}/requests/${REQ}`,
    ops: edgeOps,
    waitFor: "At the edge",
  },
  {
    area,
    name: "edge-request-waterfall",
    route: `${p}/requests/${REQ}?view=waterfall`,
    ops: edgeOps,
    waitFor: "At the edge",
  },
  {
    area,
    name: "edge-request-real",
    route: `${p}/requests/${REQ_REAL}?view=waterfall`,
    ops: edgeOps,
    waitFor: "At the edge",
  },
  {
    area,
    name: "edge-request-mismatch",
    route: `${p}/requests/${REQ_MISMATCH}`,
    ops: edgeOps,
    waitFor: "At the edge",
  },
  {
    area,
    name: "edge-request-nolog",
    route: `${p}/requests/${REQ_NOLOG}`,
    ops: edgeOps,
    waitFor: "Edge log not available",
  },
  {
    area,
    name: "edge-only",
    route: `${p}/requests/${ONLY_ID}`,
    ops: edgeOps,
    waitFor: "At the edge",
  },
  ...cfShots,
  { area, name: "admin-requests", route: "/admin/requests", ops: requestOps },
  {
    area,
    name: "admin-request",
    route: `/admin/requests/${instanceRows[0].request_id}`,
    ops: requestOps,
  },
  {
    area,
    name: "admin-request-settings",
    route: "/admin/requests/settings",
    ops: requestOps,
    waitFor: "Keep expression",
  },
];
