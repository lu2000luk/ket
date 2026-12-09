// OpenTelemetry views (12 §6.4): the shapes of the otel_* Ops and the pure helpers of the trace waterfall and the
// log list (span tree order, bar geometry, durations, severity tones).

import type { Tone } from "@/components/status-badge";

export interface TraceSummary {
  trace_id: string;
  start: string;
  duration_ms: number;
  root_service: string;
  root_name: string;
  span_count: number;
  error_count: number;
  user_id: string | null;
  /** federated rows: the first source that has it (21 §4.5) */
  source?: string;
}

export interface TracesPage {
  traces: TraceSummary[];
  next: string | null;
  histogram: { min_ms: number; max_ms: number; count: number }[] | null;
  services: string[] | null;
}

export interface SpanEvent {
  name: string;
  offset_ns: number;
  attributes: Record<string, unknown>;
}

export interface Span {
  span_id: string;
  parent_span_id: string | null;
  name: string;
  kind: string;
  status: "unset" | "ok" | "error";
  status_message: string | null;
  service: string;
  scope: string | null;
  ts: string;
  offset_ns: number;
  duration_ns: number;
  attributes: Record<string, unknown>;
  resource: Record<string, unknown>;
  events: SpanEvent[];
  links: Record<string, unknown>[];
  user_id: string | null;
  distinct_id: string | null;
  session_id: string | null;
  /** with `federated`: local, a peer or the integration the span came from */
  source?: string | null;
}

export interface TraceAiRequest {
  id: string;
  ts: string;
  span_id: string | null;
  model: string;
  status: string;
  latency_ms: number | null;
}

export interface TraceCrash {
  id: string;
  ts: string;
  level: string;
  exception_type: string;
  message: string;
  issue_id: string | null;
}

export interface Trace {
  trace_id: string;
  start: string;
  duration_ms: number;
  span_count: number;
  error_count: number;
  services: string[];
  spans: Span[];
  truncated: boolean;
  ai_requests: TraceAiRequest[] | null;
  crashes: TraceCrash[] | null;
  /** with `federated`: every source asked and how it answered */
  sources?: ObsSourceStatus[] | null;
}

/** A federation source of `obs.sources` (21 §4.4). */
export interface ObsSource {
  name: string;
  type: "local" | "peer" | "integration";
  kind: string;
  signals: ("traces" | "logs" | "metrics")[];
  status: string;
  error: string | null;
  integration_id: string | null;
  importable: boolean;
}

/** How one source answered a federated query. */
export interface ObsSourceStatus {
  name: string;
  type: "local" | "peer" | "integration";
  kind: string;
  status: "ok" | "error" | "timeout" | "skipped";
  error: string | null;
  partial: boolean;
  took_ms: number;
  items: number;
}

export interface ObsQueryResult<R> {
  shape: string;
  result: R;
  sources: ObsSourceStatus[];
  partial: boolean;
  cached: boolean;
}

/** A federated `trace_search` row (string keys, times in ms). */
export interface FedTrace {
  trace_id: string;
  root_service: string | null;
  root_name: string | null;
  start_ms: number;
  duration_ms: number;
  span_count: number;
  error_count: number;
  user_id?: string | null;
  source: string;
}

/** A federated `log_search` record. */
export interface FedLog {
  time_ns: number;
  service: string | null;
  severity_number: number | null;
  severity_text: string | null;
  body: string | null;
  event_name?: string | null;
  trace_id: string | null;
  span_id: string | null;
  scope?: string | null;
  attributes: Record<string, unknown> | null;
  resource?: Record<string, unknown> | null;
  user_id?: string | null;
  distinct_id?: string | null;
  source: string;
}

/** A federated trace summary as a traces grid row. */
export function fedTraceRow(t: FedTrace): TraceSummary {
  return {
    trace_id: t.trace_id,
    start: new Date(t.start_ms).toISOString(),
    duration_ms: t.duration_ms,
    root_service: t.root_service ?? "",
    root_name: t.root_name ?? "",
    span_count: t.span_count,
    error_count: t.error_count,
    user_id: t.user_id ?? null,
    source: t.source,
  };
}

/** A federated log record as a logs grid row. */
export function fedLogRow(l: FedLog): LogRecord {
  const n = l.severity_number ?? 0;
  const severity =
    n >= 1 && n <= 24
      ? SEVERITIES[Math.floor((n - 1) / 4)]
      : (l.severity_text || "unspecified").toLowerCase();
  return {
    ts: new Date(Math.floor(l.time_ns / 1_000_000)).toISOString(),
    severity_number: n,
    severity,
    body: l.body ?? "",
    event_name: l.event_name ?? null,
    service: l.service ?? "",
    trace_id: l.trace_id,
    span_id: l.span_id,
    scope: l.scope ?? null,
    attributes: l.attributes ?? {},
    resource: l.resource ?? {},
    user_id: l.user_id ?? null,
    distinct_id: l.distinct_id ?? null,
    source: l.source,
  };
}

const ms = (v: unknown) => (typeof v === "string" ? Date.parse(v) : undefined);

/** An otel_traces.list input as a federated `trace_search` query (the user filter has no federated form). */
export function toTraceSearch(i: Record<string, unknown>): Record<string, unknown> {
  return {
    from_ms: ms(i.from),
    to_ms: ms(i.to),
    service: i.service,
    span_name: i.q,
    status: i.errors ? "error" : undefined,
    min_duration_ms: i.min_duration_ms,
    max_duration_ms: i.max_duration_ms,
    limit: i.limit,
  };
}

/** An otel_logs.search input as a federated `log_search` query (span and user filters have no federated form). */
export function toLogSearch(i: Record<string, unknown>): Record<string, unknown> {
  const sev = SEVERITIES.indexOf(i.severity as (typeof SEVERITIES)[number]);
  return {
    from_ms: ms(i.from),
    to_ms: ms(i.to),
    services: typeof i.service === "string" ? [i.service] : undefined,
    min_severity: sev >= 0 ? sev * 4 + 1 : undefined,
    contains: i.q,
    trace_id: i.trace_id,
    attributes: (i.attributes as { key: string; value: string }[] | undefined)?.map((a) => [
      a.key,
      a.value,
    ]),
    limit: i.limit,
  };
}

/** The `?sources=` selection: undefined is every source. */
export function parseSources(v: unknown): string[] | undefined {
  return typeof v === "string" && v !== "" ? v.split(",").filter(Boolean) : undefined;
}

/** True when the selection reaches past Ket's own tables (the federated read is needed). */
export function federatedPick(available: ObsSource[], picked: string[] | undefined): boolean {
  const names = picked ?? available.map((s) => s.name);
  return names.some((n) => n !== "local" && available.some((s) => s.name === n));
}

export interface LogRecord {
  ts: string;
  severity_number: number;
  severity: string;
  body: string;
  event_name: string | null;
  service: string;
  trace_id: string | null;
  span_id: string | null;
  scope: string | null;
  attributes: Record<string, unknown>;
  resource: Record<string, unknown>;
  user_id: string | null;
  distinct_id: string | null;
  /** federated rows: the source the record came from */
  source?: string;
}

export interface MetricName {
  name: string;
  kind: "gauge" | "sum" | "histogram" | "exp_histogram" | "summary";
  unit: string;
  temporality: "delta" | "cumulative" | null;
  monotonic: boolean;
  services: string[];
  series: number;
  last_seen: string;
  attribute_keys: string[];
}

export const SEVERITIES = ["trace", "debug", "info", "warn", "error", "fatal"] as const;
export const AGGREGATIONS = [
  "avg",
  "sum",
  "min",
  "max",
  "count",
  "last",
  "p50",
  "p90",
  "p99",
  "increase",
] as const;
export type Aggregation = (typeof AGGREGATIONS)[number];

/** A stored `otel_metric` insight query (`Ket.Insights.Saved`). */
export interface MetricQuery {
  kind: "otel_metric";
  name: string;
  aggregation?: Aggregation;
  group_by?: string;
  filters?: { key: string; value: string }[];
  interval?: "minute" | "hour" | "day";
  range?: "1h" | "24h" | "7d" | "30d" | "90d";
  viz?: Record<string, unknown>;
}

/** The status tone of a log severity. */
export function severityTone(severity: string): Tone {
  switch (severity) {
    case "fatal":
    case "error":
      return "error";
    case "warn":
      return "warning";
    case "info":
      return "info";
    default:
      return "neutral";
  }
}

/** A duration in ms as people read it: 840 µs, 12.4 ms, 1.25 s, 2 m 05 s. */
export function fmtDuration(ms: number): string {
  if (!Number.isFinite(ms)) return "—";
  if (ms < 1) return `${Math.round(ms * 1000)} µs`;
  if (ms < 10) return `${ms.toFixed(2)} ms`;
  if (ms < 1000) return `${ms < 100 ? ms.toFixed(1) : Math.round(ms)} ms`;
  if (ms < 60_000) return `${(ms / 1000).toFixed(ms < 10_000 ? 2 : 1)} s`;
  const s = Math.round(ms / 1000);
  return `${Math.floor(s / 60)} m ${String(s % 60).padStart(2, "0")} s`;
}

export const nsToMs = (ns: number) => ns / 1_000_000;

export interface WaterfallRow {
  span: Span;
  depth: number;
  /** left edge and width in % of the trace */
  left: number;
  width: number;
  /** ids of the children (for collapse) */
  children: number;
}

/**
 * The spans in tree order (each parent before its children, siblings by start), with their depth and bar geometry.
 * A span whose parent is missing from the trace (not received yet, or past the 5000 cap) is a root. Spans of a
 * collapsed id hide their descendants.
 */
export function waterfall(
  spans: Span[],
  collapsed: ReadonlySet<string> = new Set(),
): WaterfallRow[] {
  const ids = new Set(spans.map((s) => s.span_id));
  const kids = new Map<string, Span[]>();
  const roots: Span[] = [];
  for (const s of spans) {
    const p = s.parent_span_id;
    if (p && ids.has(p) && p !== s.span_id) {
      const list = kids.get(p) ?? [];
      list.push(s);
      kids.set(p, list);
    } else roots.push(s);
  }
  const byStart = (a: Span, b: Span) => a.offset_ns - b.offset_ns;
  const total = Math.max(1, ...spans.map((s) => s.offset_ns + s.duration_ns));
  const out: WaterfallRow[] = [];
  const seen = new Set<string>();
  const walk = (s: Span, depth: number) => {
    if (seen.has(s.span_id)) return;
    seen.add(s.span_id);
    const children = (kids.get(s.span_id) ?? []).sort(byStart);
    out.push({
      span: s,
      depth,
      left: (s.offset_ns / total) * 100,
      width: Math.max((s.duration_ns / total) * 100, 0.2),
      children: children.length,
    });
    if (!collapsed.has(s.span_id)) for (const c of children) walk(c, depth + 1);
  };
  for (const r of roots.sort(byStart)) walk(r, 0);
  return out;
}

/** Evenly spaced tick offsets (ms) for a trace of `totalMs`: 0 and 3-5 round steps. */
export function ticks(totalMs: number): number[] {
  if (totalMs <= 0) return [0];
  const raw = totalMs / 4;
  const pow = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 2.5, 5, 10].map((m) => m * pow).find((s) => totalMs / s <= 5) ?? raw;
  const out: number[] = [];
  for (let v = 0; v <= totalMs + 1e-9; v += step) out.push(v);
  return out;
}

/** The service of each span, colored by its first appearance: chart color index 1..10. */
export function serviceColors(spans: Span[]): Map<string, number> {
  const m = new Map<string, number>();
  for (const s of spans) if (!m.has(s.service)) m.set(s.service, (m.size % 10) + 1);
  return m;
}

/** Where a bar's duration label goes in a `trackPx`-wide track: after the bar, before it, or inside its start. */
export function labelSide(
  left: number,
  width: number,
  trackPx: number,
  labelPx = 64,
): "after" | "before" | "inside" {
  if (((100 - left - width) / 100) * trackPx >= labelPx) return "after";
  if ((left / 100) * trackPx >= labelPx) return "before";
  return "inside";
}

/** The duration histogram with the empty power-of-two buckets between its first and last bucket filled in. */
export function fillBuckets(
  hist: { min_ms: number; max_ms: number; count: number }[],
): { min_ms: number; max_ms: number; count: number }[] {
  if (hist.length === 0) return hist;
  const by = new Map(hist.map((b) => [b.max_ms, b]));
  const out = [];
  for (let max = hist[0].max_ms; max <= hist[hist.length - 1].max_ms; max *= 2)
    out.push(by.get(max) ?? { min_ms: max === 2 ? 0 : max / 2, max_ms: max, count: 0 });
  return out;
}
