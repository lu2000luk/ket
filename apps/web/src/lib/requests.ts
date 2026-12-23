// Request analysis (13 §17–§19): the shapes of the request_traces.* and request_trace_settings.* Ops and the pure
// helpers of the request pages: the critical path, self time, the flamegraph's lanes, the post-response split, link
// chips (only what the API resolved) and the id box's classification.

import type { Tone } from "@/components/status-badge";
import { fmtDuration, type LogRecord, type Span } from "@/lib/otel";

export interface RequestTrace {
  request_id: string;
  env_id: string | null;
  ts: string;
  trace_id: string;
  root_span_id: string;
  client_request_id: string | null;
  type: string;
  route: string;
  method: string;
  op: string | null;
  listener: string;
  status: number;
  error_code: string | null;
  duration_us: number;
  ttfb_us: number;
  post_us: number;
  bytes_in: number;
  bytes_out: number;
  ip: string | null;
  country: string | null;
  region: string | null;
  city: string | null;
  asn: number | null;
  user_agent: string | null;
  user_id: string | null;
  distinct_id: string | null;
  key_id: string | null;
  member_id: string | null;
  ai_request_id: string | null;
  model: string | null;
  alias: string | null;
  provider: string | null;
  ai_cache: string | null;
  script_ids: string[];
  invocation_ids: string[];
  cache_hits: string[];
  link_kinds: string[];
  span_count: number;
  error_count: number;
  keep_reason: string;
  /** who sent it, classified when recorded (older rows read as other) */
  source: RequestSource;
  partial: boolean;
  node: string;
  ket_version: string;
  retention_days: number;
  /** the edge it came through (27 §9.2, 28 §13.1); the rest is empty off an edge */
  edge_kind?: string | null;
  /** Railway's request id, or Cloudflare's ray id */
  edge_request_id?: string | null;
  edge_region?: string | null;
  edge_queue_us?: number | null;
  replica_id?: string | null;
  replica_region?: string | null;
  deployment_id?: string | null;
}

/** What Cloudflare's HTTP request row says beyond Railway's (28 §14). */
export interface CloudflareLog {
  zone: string | null;
  /** the ray of the request whose Worker made this one */
  parent_ray_id: string | null;
  cache_status: string | null;
  /** null: Cloudflare got no answer from the origin, or did not ask it */
  origin_status: number | null;
  ttfb_ms: number | null;
  tls_protocol: string | null;
  security_action: string | null;
  security_source: string | null;
  security_rule: string | null;
  security_rule_id: string | null;
  worker_script: string | null;
  worker_status: string | null;
  worker_subrequest: boolean;
  worker_cpu_ms: number | null;
  worker_wall_ms: number | null;
}

/** The edge's HTTP log of a request (`railway_edge.*`, `cloudflare_edge.*`, the `edge` of `request_traces.get`). */
export interface EdgeHttpLog {
  edge_request_id: string;
  edge_kind: EdgeKind;
  cloudflare: CloudflareLog | null;
  /** Ket's `req_`; null: edge only */
  request_id: string | null;
  ts: string;
  service_id: string | null;
  deployment_id: string | null;
  replica_id: string | null;
  method: string;
  path: string;
  host: string | null;
  /** what the client got from the edge */
  status: number;
  total_ms: number;
  upstream_ms: number;
  edge_region: string | null;
  upstream_address: string | null;
  upstream_proto: string | null;
  downstream_proto: string | null;
  upstream_errors: string | null;
  response_details: string | null;
  ip: string | null;
  user_agent: string | null;
  rx_bytes: number;
  tx_bytes: number;
  edge_only: boolean;
}

export const EDGE_KINDS = ["railway", "cloudflare"] as const;
export type EdgeKind = (typeof EDGE_KINDS)[number];

/** One firewall event of a ray id (Logpush `firewall_events`). */
export interface SecurityEvent {
  ts: string;
  action: string;
  source: string | null;
  rule_id: string | null;
  rule: string | null;
}

/** The Worker run of a ray id: from its spans, its Trace Event or the HTTP request row. */
export interface EdgeWorker {
  script: string | null;
  outcome: string | null;
  cpu_ms: number | null;
  wall_ms: number | null;
}

export interface TraceEdge {
  source: EdgeKind;
  /** false: the edge's log is not stored (yet) */
  available: boolean;
  http_log: EdgeHttpLog | null;
  spans_imported: number;
  fetched_at: string | null;
  console_url?: string | null;
  /** Cloudflare only */
  security?: SecurityEvent[];
  worker?: EdgeWorker | null;
}

export interface ReqSpan {
  span_id: string;
  parent_span_id: string | null;
  name: string;
  kind: string;
  status: "ok" | "error";
  status_message: string | null;
  start_us: number;
  duration_us: number;
  cached: boolean;
  phase: "pre_response" | "post_response";
  aggregate: { count: number; total_us: number; max_us: number } | null;
  attributes: Record<string, unknown>;
  events: { name: string; offset_us: number; attributes: Record<string, unknown> }[];
  links: { trace_id: string; span_id: string; attributes: Record<string, unknown> }[];
}

export interface TraceLink {
  kind: string;
  id: string;
  parent: string | null;
  href: string | null;
}

export interface TraceInvocation {
  inv_id: string;
  script_id: string;
  hook: string;
  hook_class: string;
  status: string;
  ts: string;
  wall_us: number;
  follow_up: boolean;
}

export interface RequestTraceDetail {
  trace: RequestTrace;
  links: TraceLink[];
  spans: ReqSpan[];
  invocations: TraceInvocation[];
  /** the edge's view of the request; null or absent when it did not come through an edge */
  edge?: TraceEdge | null;
  tree: string | null;
  /** the customer's span that called Ket, found through the federated sources (21 §4.5) */
  customer_parent?: CustomerParent | null;
}

export interface CustomerParent {
  span_id: string;
  name: string;
  service: string;
  kind: string;
  status: string;
  duration_us: number;
  /** relative to the request's start; negative when the caller started first */
  start_us: number;
  attributes: Record<string, unknown>;
  source: string;
}

export interface TraceSettings {
  enabled: boolean;
  percent: number;
  expression: string;
  ttl_days: number;
  always_keep_errors: boolean;
  slow_ms: number | null;
  record_ratio: number;
  max_per_s: number;
  max_spans: number;
  capture: { db_statements: boolean; script_logs: boolean };
}

export interface TraceSettingsView {
  scope: "env" | "instance";
  env_id: string | null;
  settings: TraceSettings;
  overrides: string[];
  expression_error: ExprError | null;
  expression_disabled_until: string | null;
  node: { traces: boolean; max_per_s: number };
}

export interface ExprError {
  line: number;
  col: number;
  message: string;
  hint: string | null;
}

export interface TraceVariable {
  name: string;
  type: "string" | "number" | "bool" | "list";
  description: string;
}

export interface ExprTest {
  expression: string;
  error: ExprError | null;
  matches: number;
  results: {
    index: number;
    request_id: string | null;
    match: boolean;
    values: Record<string, unknown> | null;
    error: string | null;
  }[];
}

export const REQUEST_TYPES = [
  "ai",
  "api",
  "mcp",
  "ingest",
  "flags",
  "ofrep",
  "computed",
  "git",
  "otlp",
  "webhook",
  "objects",
  "oauth",
  "other",
] as const;
export const REQUEST_SOURCES = [
  "dashboard",
  "scripts",
  "custom_route",
  "ai_proxy",
  "other",
] as const;
export type RequestSource = (typeof REQUEST_SOURCES)[number];
export const KEEP_REASONS = ["error", "slow", "forced", "sampled"] as const;
export const LINK_KINDS = [
  "ai_request",
  "script_invocation",
  "agent_run",
  "crash",
  "webhook_delivery",
  "flag_explain",
  "job",
  "event_batch",
  "journey_enrollment",
  "message_delivery",
  "customer_trace",
  "cloudflare_ray",
] as const;

export const usToMs = (us: number) => us / 1000;
export const fmtUs = (us: number | null | undefined) =>
  us == null ? "—" : fmtDuration(usToMs(us));

/** The tone of an HTTP status: 5xx error, 4xx warning, else success. */
export function statusTone(status: number): Tone {
  if (status >= 500) return "error";
  if (status >= 400) return "warning";
  return "success";
}

export const spanEnd = (s: ReqSpan) => s.start_us + s.duration_us;

function childrenOf(spans: ReqSpan[]): { roots: ReqSpan[]; kids: Map<string, ReqSpan[]> } {
  const ids = new Set(spans.map((s) => s.span_id));
  const kids = new Map<string, ReqSpan[]>();
  const roots: ReqSpan[] = [];
  for (const s of spans) {
    const p = s.parent_span_id;
    if (p && ids.has(p) && p !== s.span_id) kids.set(p, [...(kids.get(p) ?? []), s]);
    else roots.push(s);
  }
  return { roots, kids };
}

/**
 * The critical path (13 §19): from the root, the chain of children that determines each parent's end. At a span,
 * the child that ends last (before the span's end) is on the path; then, before that child's start, the sibling that
 * ends last, and so on (sequential siblings all count, concurrent ones only when they finish last), recursively.
 */
export function criticalPath(spans: ReqSpan[]): Set<string> {
  const { roots, kids } = childrenOf(spans);
  const out = new Set<string>();
  const visit = (s: ReqSpan, depth: number) => {
    out.add(s.span_id);
    if (depth > 256) return;
    // children sorted by end, latest first
    const list = [...(kids.get(s.span_id) ?? [])].sort((a, b) => spanEnd(b) - spanEnd(a));
    let until = spanEnd(s);
    for (const c of list) {
      if (spanEnd(c) > until) continue;
      visit(c, depth + 1);
      until = c.start_us;
    }
  };
  // a child that ends after its parent (post-response work on an early-ending parent) still counts from the root
  for (const r of roots) {
    const list = [...(kids.get(r.span_id) ?? [])];
    const end = Math.max(spanEnd(r), ...list.map(spanEnd));
    visit({ ...r, duration_us: end - r.start_us }, 0);
  }
  return out;
}

/** A span's self time: its duration minus the union of its children's intervals (clipped to the span). */
export function selfTime(span: ReqSpan, spans: ReqSpan[]): number {
  const start = span.start_us;
  const end = spanEnd(span);
  const parts = spans
    .filter((s) => s.parent_span_id === span.span_id && s.span_id !== span.span_id)
    .map((s) => [Math.max(start, s.start_us), Math.min(end, spanEnd(s))] as const)
    .filter(([a, b]) => b > a)
    .sort((x, y) => x[0] - y[0]);
  let covered = 0;
  let cur: [number, number] | null = null;
  for (const [a, b] of parts) {
    if (cur && a <= cur[1]) cur[1] = Math.max(cur[1], b);
    else {
      if (cur) covered += cur[1] - cur[0];
      cur = [a, b];
    }
  }
  if (cur) covered += cur[1] - cur[0];
  return Math.max(0, span.duration_us - covered);
}

/** The root of a span set: the first span whose parent is not in the set (Ket's root adopts the edge's traceparent). */
export function rootOf(spans: ReqSpan[]): ReqSpan | undefined {
  const ids = new Set(spans.map((s) => s.span_id));
  return spans.find((s) => !s.parent_span_id || !ids.has(s.parent_span_id)) ?? spans[0];
}

/**
 * The offset (µs) where the client got its last byte: the root's `response.end` event (event offsets count from the
 * set's start, like span starts), else the root's start plus the summary's duration.
 */
export function responseEnd(spans: ReqSpan[], trace: Pick<RequestTrace, "duration_us">): number {
  const root = rootOf(spans);
  const ev = root?.events.find((e) => e.name === "response.end");
  return ev ? ev.offset_us : (root?.start_us ?? 0) + trace.duration_us;
}

/** Who recorded a span that is not Ket's: Railway's edge or a Cloudflare Worker (`ket.source`). */
export function spanEdge(s: Pick<ReqSpan, "attributes">): EdgeKind | null {
  const v = s.attributes["ket.source"];
  return v === "railway" || v === "cloudflare" ? v : null;
}

/** A span an edge recorded, or one drawn from its HTTP log (`ket.synthetic`). */
export const isEdgeSpan = (s: Pick<ReqSpan, "attributes">) =>
  spanEdge(s) !== null || s.attributes["ket.synthetic"] === true;

const shift = (s: ReqSpan, by: number): ReqSpan =>
  by === 0
    ? s
    : {
        ...s,
        start_us: s.start_us + by,
        events: s.events.map((e) => ({ ...e, offset_us: e.offset_us + by })),
      };

/** Ket's own spans (the flamegraph's: edge time is not Ket's time), starting at 0. */
export function ketSpans(spans: ReqSpan[]): ReqSpan[] {
  const own = spans.filter((s) => !isEdgeSpan(s));
  const t0 = Math.min(...own.map((s) => s.start_us));
  return Number.isFinite(t0) ? own.map((s) => shift(s, -t0)) : own;
}

const synthetic = (
  id: string,
  parent: string | null,
  name: string,
  start: number,
  duration: number,
  error: boolean,
  attributes: Record<string, unknown>,
): ReqSpan => ({
  span_id: id,
  parent_span_id: parent,
  name,
  kind: "server",
  status: error ? "error" : "ok",
  status_message: null,
  start_us: start,
  duration_us: Math.max(0, Math.round(duration)),
  cached: false,
  phase: "pre_response",
  aggregate: null,
  attributes: { "ket.synthetic": true, ...attributes },
  events: [],
  links: [],
});

export const EDGE_SPAN = "edge.synthetic";

/**
 * How long before Ket's root the edge started: the edge queue time; at Cloudflare, which sends no start time by
 * default, the row's own start when the origin's time still fits behind it (else the clocks disagree: 0).
 */
function edgeLead(log: EdgeHttpLog, trace: RequestTraceDetail["trace"]): number {
  const queue = Math.max(0, trace.edge_queue_us ?? 0);
  if (queue > 0 || log.edge_kind !== "cloudflare") return queue;
  const lead = (Date.parse(trace.ts) - Date.parse(log.ts)) * 1000;
  return lead > 0 && lead + log.upstream_ms * 1000 <= log.total_ms * 1000 ? lead : 0;
}

/**
 * The waterfall's spans (27 §11.2, 28 §14) and how far Ket's spans moved right (`offsetUs`, for the response marker).
 * Real edge and Worker spans are drawn as stored. Without them, a request with an edge log gets synthetic bars around
 * Ket's root, laid out from the root's start: `railway.edge` or `cloudflare.edge` for the time at the edge,
 * `edge.queue` (the edge queue time) before Ket's root, and `edge.upstream` (the edge's upstream time) holding Ket's
 * root. Everything is shifted so the earliest bar starts at 0.
 */
export function waterfallSpans(d: Pick<RequestTraceDetail, "spans" | "edge" | "trace">): {
  spans: ReqSpan[];
  offsetUs: number;
} {
  if (d.spans.some((s) => spanEdge(s))) {
    const root = rootOf(ketSpans(d.spans));
    const own = d.spans.find((s) => s.span_id === root?.span_id);
    return { spans: d.spans, offsetUs: own?.start_us ?? 0 };
  }
  const own = ketSpans(d.spans);
  const log = d.edge?.http_log;
  const root = rootOf(own);
  if (!log || !root) return { spans: own, offsetUs: 0 };
  const queue = Math.max(0, d.trace.edge_queue_us ?? 0);
  const lead = edgeLead(log, d.trace);
  const cf = log.edge_kind === "cloudflare";
  const up = Math.max(0, log.upstream_ms * 1000);
  const total = Math.max(log.total_ms * 1000, lead + up);
  const region = log.edge_region ?? d.trace.edge_region;
  const err = log.status >= 500;
  const upId = `${EDGE_SPAN}.upstream`;
  const from = { "ket.edge": log.edge_kind };
  const out: ReqSpan[] = [
    synthetic(
      EDGE_SPAN,
      null,
      [cf ? "cloudflare.edge" : "railway.edge", region].filter(Boolean).join(" "),
      -lead,
      total,
      err,
      {
        ...from,
        [cf ? "cloudflare.ray_id" : "railway.request_id"]: log.edge_request_id,
        [cf ? "cloudflare.colo" : "railway.edge"]: region,
        "http.response.status_code": log.status,
      },
    ),
    ...(queue > 0
      ? [synthetic(`${EDGE_SPAN}.queue`, EDGE_SPAN, "edge.queue", -queue, queue, false, from)]
      : []),
    synthetic(upId, EDGE_SPAN, "edge.upstream", 0, up, false, {
      ...from,
      "server.address": log.upstream_address,
      "network.protocol.name": log.upstream_proto,
    }),
    ...own.map((s) => (s.span_id === root.span_id ? { ...s, parent_span_id: upId } : s)),
  ];
  return { spans: out.map((s) => shift(s, lead)), offsetUs: lead };
}

/** The edge's status differs from Ket's: the client got the edge's (a 502 while Ket answered 200, say). */
export const edgeMismatch = (ket: number, edge: number) => ket !== edge;

/** A Railway id shortened for chips (the first 8 characters of a UUID). */
export const shortRailwayId = (id: string) => (id.length > 12 ? id.slice(0, 8) : id);

/** The spans after the response (`phase: post_response`) and the ones before it. */
export function splitPhase(spans: ReqSpan[]): { pre: ReqSpan[]; post: ReqSpan[] } {
  return {
    pre: spans.filter((s) => s.phase !== "post_response"),
    post: spans.filter((s) => s.phase === "post_response"),
  };
}

/** A span's label in the flamegraph: aggregate spans carry their count (`ai.stream ×412`). */
export const spanLabel = (s: ReqSpan) => (s.aggregate ? `${s.name} ×${s.aggregate.count}` : s.name);

export const SPAN_CATEGORIES = [
  "db",
  "ket",
  "script",
  "http",
  "ai",
  "cache",
  "queue",
  "hooks",
  "edge",
] as const;
export type SpanCategory = (typeof SPAN_CATEGORIES)[number];

/** A span's color group by its name: queue and hooks words first, then the first segment (anything else is Ket's). */
export function spanCategory(name: string): SpanCategory {
  const n = name.toLowerCase();
  const head = n.split(/[.\s]/)[0];
  if (["db", "sql", "repo", "ecto", "analytics", "postgres", "clickhouse"].includes(head))
    return "db";
  if (/(^|[._])(enqueue|jobs?|oban|queue|wal_append|fan_out)([._]|$)/.test(n)) return "queue";
  if (/(^|\.)hooks?(\.|$)/.test(n)) return "hooks";
  if (/(^|\.)cache(\.|$)/.test(n)) return "cache";
  if (head === "ai") return "ai";
  if (["script", "scripts", "kex", "fn"].includes(head)) return "script";
  if (["http", "net", "fetch", "outbound", "connector", "webhooks"].includes(head)) return "http";
  return "ket";
}

/** A Cloudflare ray id, with or without the data center. */
export const isRay = (id: string) => /^[0-9a-f]{16}(-[A-Z]{3,4})?$/.test(id.trim());

/** The 16 digits of a ray id: how Cloudflare's own logs and spans name it. */
export const bareRay = (id: string) => id.trim().split("-")[0];

/**
 * The ray ids of a request's Worker runs: its own, the one its caller's Worker sent (`ket-edge-ray`), and the parent
 * ray its stored HTTP row names (a Worker without the SDK).
 */
export function raysOf(d: Pick<RequestTraceDetail, "trace" | "links" | "edge">): string[] {
  const own = d.trace.edge_kind === "cloudflare" ? d.trace.edge_request_id : null;
  const linked = d.links.filter((l) => l.kind === "cloudflare_ray").map((l) => l.id);
  const parent = d.edge?.http_log?.cloudflare?.parent_ray_id;
  return [
    ...new Set([own, ...linked, parent].filter((r): r is string => !!r && isRay(r)).map(bareRay)),
  ];
}

/** The script log lines a trace recorded as span events (`capture.script_logs`), in the log grid's shape. */
export function scriptLogs(spans: ReqSpan[], trace: Pick<RequestTrace, "ts" | "trace_id">) {
  const own = ketSpans(spans);
  // offsets count from the earliest span, which may be a Worker's; `ts` is when Ket's root began
  const start = Date.parse(trace.ts) - (rootOf(own)?.start_us ?? 0) / 1000;
  const number: Record<string, number> = { debug: 5, info: 9, log: 9, warn: 13, error: 17 };
  return own.flatMap((s) =>
    s.events
      .filter((e) => e.name === "log")
      .map((e): LogRecord => {
        const level = String(e.attributes["log.level"] ?? "info").toLowerCase();
        return {
          ts: new Date(start + e.offset_us / 1000).toISOString(),
          severity_number: number[level] ?? 9,
          severity: level === "log" ? "info" : level,
          body: String(e.attributes["log.message"] ?? ""),
          event_name: null,
          service: "ket",
          trace_id: trace.trace_id,
          span_id: s.span_id,
          scope: s.name,
          attributes: {},
          resource: {},
          user_id: null,
          distinct_id: null,
        };
      }),
  );
}

/** One list from several log reads, oldest first; a line two reads returned (by trace id and by ray) shows once. */
export function mergeLogs(...lists: LogRecord[][]): LogRecord[] {
  const seen = new Set<string>();
  return lists
    .flat()
    .filter((l) => {
      const k = [l.ts, l.service, l.span_id, l.event_name, l.body].join("\u0000");
      return seen.has(k) ? false : seen.add(k);
    })
    .sort((a, b) => Date.parse(a.ts) - Date.parse(b.ts));
}

/** A span's color group: an edge's spans (imported or drawn from the HTTP log) are the edge, the rest by name. */
export const categoryOf = (s: Pick<ReqSpan, "name" | "attributes">): SpanCategory =>
  isEdgeSpan(s) ? "edge" : spanCategory(s.name);

/** The resolved link of a span (`ket.link.kind` / `ket.link.id`), matched against the API's links. */
export function spanLink(s: ReqSpan, links: TraceLink[]): TraceLink | undefined {
  const kind = s.attributes["ket.link.kind"];
  const id = s.attributes["ket.link.id"];
  if (typeof kind !== "string") return undefined;
  return links.find((l) => l.kind === kind && (typeof id !== "string" || l.id === id));
}

export interface FlameBox {
  span: ReqSpan;
  depth: number;
  /** left edge and width in % of the view */
  left: number;
  width: number;
}

/**
 * The icicle layout: one row per tree depth, x = time within `[from, to]` (µs), boxes outside the view dropped and
 * the rest clipped to it. Tree order (parent before children, siblings by start), so j/k walk it like the waterfall.
 */
export function flame(spans: ReqSpan[], from: number, to: number): FlameBox[] {
  const { roots, kids } = childrenOf(spans);
  const span = Math.max(to - from, 1);
  const out: FlameBox[] = [];
  const seen = new Set<string>();
  const byStart = (a: ReqSpan, b: ReqSpan) => a.start_us - b.start_us;
  const walk = (s: ReqSpan, depth: number) => {
    if (seen.has(s.span_id)) return;
    seen.add(s.span_id);
    const a = Math.max(s.start_us, from);
    const b = Math.min(spanEnd(s), to);
    if (b >= a && s.start_us <= to && spanEnd(s) >= from)
      out.push({
        span: s,
        depth,
        left: ((a - from) / span) * 100,
        width: Math.max(((b - a) / span) * 100, 0.15),
      });
    for (const c of (kids.get(s.span_id) ?? []).sort(byStart)) walk(c, depth + 1);
  };
  for (const r of roots.sort(byStart)) walk(r, 0);
  return out;
}

// a Worker's spans carry its own service name; synthetic bars name their edge first ("cloudflare.edge FRA")
const serviceOf = (s: ReqSpan) => {
  const own = s.attributes["service.name"];
  if (spanEdge(s) === "cloudflare" && typeof own === "string" && own) return own;
  if (!isEdgeSpan(s)) return "ket";
  return spanEdge(s) ?? (s.attributes["ket.edge"] === "cloudflare" ? "cloudflare" : "railway");
};

/** Request spans in the #237 waterfall's span shape (µs → ns; service "ket", the edge's name or the Worker's). */
export function asOtelSpans(spans: ReqSpan[], ts: string): Span[] {
  return spans.map((s) => ({
    span_id: s.span_id,
    parent_span_id: s.parent_span_id,
    name: spanLabel(s),
    kind: s.kind,
    status: s.status,
    status_message: s.status_message,
    service: serviceOf(s),
    scope: isEdgeSpan(s) ? (spanEdge(s) ?? "edge") : "ket.request",
    ts,
    offset_ns: s.start_us * 1000,
    duration_ns: s.duration_us * 1000,
    attributes: s.attributes,
    resource: {},
    events: s.events.map((e) => ({
      name: e.name,
      offset_ns: e.offset_us * 1000,
      attributes: e.attributes,
    })),
    links: s.links,
    user_id: null,
    distinct_id: null,
    session_id: null,
  }));
}

/**
 * The dashboard path of a resolved link: the API's env-relative `href` under `base` (`/org/project/env`); a flag
 * explain opened from a trace carries `?from=<req_>` so the explain view links back. Null when the API gave none.
 */
export function linkHref(l: TraceLink, base: string, requestId: string): string | null {
  if (!l.href) return null;
  const path = `${base}${l.href}`;
  if (l.kind !== "flag_explain") return path;
  return `${path}${path.includes("?") ? "&" : "?"}from=${encodeURIComponent(requestId)}`;
}

/** What a pasted id is: a request id (`req_`/`air_`), a 32-hex trace id, a client x-request-id, or nothing. */
export function idKind(raw: string): "request" | "trace" | "client" | null {
  const v = raw.trim();
  if (!v) return null;
  if (/^(req|air)_[0-9a-z]{10,40}$/i.test(v)) return "request";
  if (/^[0-9a-f]{32}$/i.test(v)) return "trace";
  if (/^[A-Za-z0-9._:-]{1,128}$/.test(v)) return "client";
  return null;
}

/** The id box's target id: request and trace ids lowercased (the API's form), a client id as typed. */
export function normalizeId(raw: string): string {
  const v = raw.trim();
  return idKind(v) === "client" ? v : v.toLowerCase();
}

/**
 * The other node a span ran on (a shard owner call recorded with `ket.node`, its replica and region, 27 §15), or
 * null for a span of the request's own node.
 */
export function remoteNode(
  span: Pick<ReqSpan, "attributes">,
  ownNode: string | null | undefined,
): { node: string; replica: string | null; region: string | null } | null {
  const a = span.attributes ?? {};
  const node = typeof a["ket.node"] === "string" ? a["ket.node"] : null;
  if (!node || node === ownNode) return null;
  const str = (v: unknown) => (typeof v === "string" && v !== "" ? v : null);
  return { node, replica: str(a["ket.replica_id"]), region: str(a["ket.replica_region"]) };
}
