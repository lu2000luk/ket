// Ops alert rules and incidents (12 §4): the generated shapes plus the pure helpers of the /alerts screens.
import type { OpOutput, Schemas } from "@ket/api";
import type { Tone } from "@/components/status-badge";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

export type OpsRule = Schemas["AlertRule"];
export type OpsIncident = Schemas["AlertIncident"];
export type OpsDelivery = Schemas["AlertDelivery"];
export type OpsSettings = Schemas["AlertSettings"];
export type OpsMetric = NonNullable<OpOutput<"alert_rules.metrics">["metrics"]>[number];
export type Preview = OpOutput<"alert_rules.test">;

/** The scope ids every alert Op takes: org only (instance rules), project, or env. */
export type AlertScope = {
  org_id: string;
  project_id?: string;
  env_id?: string;
};

export interface Route {
  integration: string;
  min_severity?: string;
  notify_resolved?: boolean | null;
  quiet_hours?: QuietHours | null;
}

export interface QuietHours {
  from: string;
  to: string;
  tz?: string;
  days?: string[];
  mode?: "suppress" | "defer";
  except_severity?: string[];
}

export const SEVERITIES = ["critical", "error", "warning", "info"] as const;
export const OPS = [">", ">=", "<", "<=", "==", "!="] as const;
export const DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"] as const;
export const WINDOWS = [60, 300, 900, 1800, 3600, 21_600, 86_400];

export const severityTone = (s?: string | null): Tone =>
  s === "critical" || s === "error" ? "error" : s === "warning" ? "warning" : "info";

export const stateTone = (i: Pick<OpsIncident, "state" | "acked_at">): Tone =>
  i.state === "resolved"
    ? "success"
    : i.state === "pending"
      ? "warning"
      : i.acked_at
        ? "neutral"
        : "error";

export const severityLabel = (s?: string | null) =>
  t(`oa.severity_${s ?? "warning"}` as MessageKey);

/** "1 min", "1 hour" style label of a window in seconds. */
export function windowLabel(s: number): string {
  if (s % 3600 === 0) return t("oa.window_h", { n: s / 3600 });
  return t("oa.window_n", { n: Math.round(s / 60) });
}

/** A value in the metric's unit ("8.3 %", "1,200 ms", a 0.08 ratio as "8 %"). */
export function formatValue(v: number | null | undefined, unit?: string | null): string {
  if (v == null) return "—";
  if (unit === "ratio") return `${formatNumber(Math.round(v * 10_000) / 100)} %`;
  const n = formatNumber(Math.round(v * 100) / 100);
  if (!unit || unit === "count") return n;
  return unit === "%" ? `${n} %` : `${n} ${unit}`;
}

const STATE_METRICS = new Set(["krm.offline", "krm.config", "krm.buffer"]);

/** "p95 Script duration > 500 ms over 5 min" or "on each export.failed". */
export function conditionText(
  r: Pick<OpsRule, "kind" | "metric" | "aggregation" | "op" | "threshold" | "window_s"> & {
    filters?: Record<string, unknown> | null;
    for_s?: number | null;
  },
  m?: Pick<OpsMetric, "title" | "unit" | "aggregations">,
): string {
  if (r.kind === "event") return t("oa.on_event", { event: r.metric ?? "" });
  // a node metric rule reads as the KRM series it watches
  const series = r.metric === "krm.metric" ? r.filters?.metric : undefined;
  const title = typeof series === "string" ? series : (m?.title ?? r.metric ?? "");
  // a metric with one aggregation (a rate, a gauge) needs no prefix
  const agg = r.aggregation && (m?.aggregations?.length ?? 2) > 1 ? `${r.aggregation} ` : "";
  // monitor state metrics read the current state: no window, the delay is for_s
  const state = STATE_METRICS.has(r.metric ?? "");
  const when = state
    ? r.for_s
      ? ` ${t("oa.for_w", { w: windowLabel(r.for_s) })}`
      : ""
    : ` ${t("oa.over", { w: windowLabel(r.window_s ?? 300) })}`;
  // "Monitor offline for 2 min", not "> 0": a state is on or off
  if (state && r.op === ">" && r.threshold === 0) return `${title}${when}`;
  return `${agg}${title} ${r.op} ${formatValue(r.threshold, m?.unit)}${when}`;
}

/** "service=api, env=…" of an incident's labels. */
export const labelText = (labels?: Record<string, unknown> | null) =>
  Object.entries(labels ?? {})
    .map(([k, v]) => `${k}=${String(v)}`)
    .join(", ");

/** Drops the keys the server fills (`quiet_hours: null`, empty notify_resolved) before a save. */
export function cleanRoutes(routes: Route[]): Route[] {
  return routes
    .filter((r) => r.integration)
    .map((r) => {
      const out: Route = { integration: r.integration };
      if (r.min_severity) out.min_severity = r.min_severity;
      if (r.notify_resolved != null) out.notify_resolved = r.notify_resolved;
      if (r.quiet_hours) out.quiet_hours = r.quiet_hours;
      return out;
    });
}
