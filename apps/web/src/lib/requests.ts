// Request analysis (13 §17–§19): the shapes of the request_traces.* and request_trace_settings.* Ops and the pure
// helpers of the request pages: the critical path, self time, the flamegraph's lanes, the post-response split, link
// chips (only what the API resolved) and the id box's classification.

import type { Tone } from "@/components/status-badge";
import { fmtDuration, type Span } from "@/lib/otel";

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

/** The offset (µs) where the client got its last byte: the root's `response.end` event, else the summary's duration. */
export function responseEnd(spans: ReqSpan[], trace: Pick<RequestTrace, "duration_us">): number {
  const root = spans.find((s) => !s.parent_span_id) ?? spans[0];
  const ev = root?.events.find((e) => e.name === "response.end");
  return ev ? root.start_us + ev.offset_us : trace.duration_us;
}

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

/** Request spans in the #237 waterfall's span shape (µs → ns; one service "ket"). */
export function asOtelSpans(spans: ReqSpan[], ts: string): Span[] {
  return spans.map((s) => ({
    span_id: s.span_id,
    parent_span_id: s.parent_span_id,
    name: spanLabel(s),
    kind: s.kind,
    status: s.status,
    status_message: s.status_message,
    service: "ket",
    scope: "ket.request",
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
