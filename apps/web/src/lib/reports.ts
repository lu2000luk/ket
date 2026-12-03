// Scheduled reports (`rpt_`, `reports.*`, 02 §10.9) and their frozen runs (`rpr_`, `report_runs.*`): the shapes the
// pages read, the schedule form <-> cron mapping, and the labels lists and facts show.
import type { Range } from "@/components/filter-bar";
import { t } from "@/lib/i18n";
import type { InsightFilter, Interval } from "@/lib/insights/types";

export type CalendarWindow = "day" | "week" | "month" | "year";

export interface ReportParams {
  range?: Range;
  window?: CalendarWindow;
  interval?: Interval;
  filters?: InsightFilter[];
  params?: Record<string, unknown>;
}

export interface Delivery {
  kind: "email" | "slack" | "webhook";
  to?: string[];
  secret?: string;
  channel?: string;
  whk?: string;
  url_secret?: string;
  signing_secret?: string;
}

export interface DeliveryOutcome {
  kind: string;
  target: string | null;
  status: "sent" | "failed";
  error?: string;
}

export interface ReportAttachments {
  inline_charts?: boolean;
  xlsx?: boolean;
  csv?: boolean;
  pdf?: boolean;
}

export type ReportSource = { dashboard: string } | { insights: string[] };

export interface ReportRun {
  id: string;
  report_id: string;
  env_id: string;
  trigger: "schedule" | "manual";
  status: "running" | "delivered" | "failed";
  ran_at: string;
  finished_at: string | null;
  window_from: string | null;
  window_to: string | null;
  summary: { tiles?: number; tile_errors?: number; facts?: number; window?: string };
  narrative: string | null;
  narrative_status: "validated" | "fallback" | "unavailable" | null;
  deliveries: DeliveryOutcome[];
  error: { message?: string } | null;
  shared: boolean;
  share_expires_at: string | null;
  frozen?: Frozen | null;
}

export interface Report {
  id: string;
  project_id: string;
  env_id: string;
  name: string;
  description: string | null;
  source: ReportSource;
  schedule: { cron: string; timezone?: string };
  params: ReportParams;
  delivery: Delivery[];
  narrative: boolean;
  /** what runs send beyond the text (15 §6.8); null = chart images only */
  attachments?: ReportAttachments | null;
  enabled: boolean;
  created_by: string;
  next_run_at: string | null;
  last_run_at: string | null;
  last_run: ReportRun | null;
  created_at: string;
  updated_at: string;
}

export interface FrozenTile {
  id: string;
  type: "insight" | "stat" | "text" | "view";
  title?: string;
  text?: string;
  w: number;
  h: number;
  insight_id?: string;
  insight_name?: string;
  kind?: string;
  viz?: Record<string, unknown>;
  insight_viz?: Record<string, unknown>;
  result?: Record<string, unknown>;
  error?: { code: string; message: string };
}

export interface Fact {
  tile: string;
  label: string;
  value: number;
  unit: string | null;
}

export interface Frozen {
  report: { id: string; name: string; description: string | null };
  ran_at: string;
  timezone: string;
  window: { from: string; to: string; interval: string; label: string };
  tiles: FrozenTile[];
  facts: Fact[];
}

// ---- schedule ----

export type Frequency = "daily" | "weekdays" | "weekly" | "monthly" | "custom";

export interface ScheduleForm {
  freq: Frequency;
  /** weekly: 1 (Monday) … 7 (Sunday); monthly: day of the month 1…28 */
  day: number;
  /** "HH:MM" on the timezone's wall clock */
  time: string;
  /** custom: the raw five-field expression */
  cron: string;
}

const two = (n: number) => String(n).padStart(2, "0");

/** The cron expression of a schedule form. */
export function toCron(s: ScheduleForm): string {
  const [h, m] = s.time.split(":").map((x) => Number.parseInt(x, 10) || 0);
  switch (s.freq) {
    case "daily":
      return `${m} ${h} * * *`;
    case "weekdays":
      return `${m} ${h} * * 1-5`;
    case "weekly":
      return `${m} ${h} * * ${s.day % 7}`;
    case "monthly":
      return `${m} ${h} ${s.day} * *`;
    default:
      return s.cron.trim();
  }
}

/** The form of a cron expression: one of the presets when it is one, else `custom`. */
export function fromCron(cron: string): ScheduleForm {
  const m = /^(\d{1,2}) (\d{1,2}) (\*|\d{1,2}) \* (\*|[0-7]|1-5)$/.exec(cron.trim());
  const base: ScheduleForm = { freq: "custom", day: 1, time: "08:00", cron };
  if (!m) return base;
  const [, min, hour, dom, dow] = m;
  const time = `${two(Number(hour))}:${two(Number(min))}`;
  if (Number(hour) > 23 || Number(min) > 59) return base;
  if (dom === "*" && dow === "*") return { ...base, freq: "daily", time };
  if (dom === "*" && dow === "1-5") return { ...base, freq: "weekdays", time };
  if (dom === "*" && dow !== "*") return { ...base, freq: "weekly", day: Number(dow) || 7, time };
  if (dow === "*" && Number(dom) >= 1 && Number(dom) <= 28)
    return { ...base, freq: "monthly", day: Number(dom), time };
  return base;
}

const WEEKDAYS = ["", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"];

/** "Every Monday at 08:00" for a cron expression (the raw expression when it is no preset). */
export function describeCron(cron: string): string {
  const f = fromCron(cron);
  switch (f.freq) {
    case "daily":
      return t("reports.every_day", { time: f.time });
    case "weekdays":
      return t("reports.every_weekday", { time: f.time });
    case "weekly":
      return t("reports.every_week", { day: weekdayLabel(f.day), time: f.time });
    case "monthly":
      return t("reports.every_month", { day: f.day, time: f.time });
    default:
      return t("reports.cron", { cron });
  }
}

export const weekdayLabel = (d: number) =>
  t(`reports.day_${WEEKDAYS[d] ?? "monday"}` as Parameters<typeof t>[0]);

/** What a run covers: "Previous week", "Last 7 days" or the dashboard's own range. */
export function windowLabel(p: ReportParams): string {
  if (p.window) return t(`reports.window_${p.window}` as Parameters<typeof t>[0]);
  if (p.range) return t(`reports.range_${p.range}` as Parameters<typeof t>[0]);
  return t("reports.range_dashboard");
}

/** One line per delivery: "Email · 2 recipients", "Slack · opsSlack", "Webhook · whk_…". */
export function deliveryLabel(d: Delivery): string {
  switch (d.kind) {
    case "email":
      return t("reports.delivery_email_n", { n: d.to?.length ?? 0 });
    case "slack":
      return d.channel
        ? t("reports.delivery_slack_channel", { channel: d.channel })
        : t("reports.delivery_slack_secret", { secret: d.secret ?? "" });
    default:
      return d.whk
        ? t("reports.delivery_webhook_endpoint", { id: d.whk })
        : t("reports.delivery_webhook_secret", { secret: d.url_secret ?? "" });
  }
}

/** The status a list shows for a report: paused, or the latest run's. */
export const reportStatus = (r: Pick<Report, "enabled" | "last_run">) =>
  !r.enabled ? "paused" : (r.last_run?.status ?? "scheduled");

/** A fact's value as the delivered summary writes it. */
export function factValue(f: Fact): string {
  const n = f.value;
  const s = Number.isInteger(n)
    ? new Intl.NumberFormat("en").format(n)
    : new Intl.NumberFormat("en", { maximumFractionDigits: 2 }).format(n);
  return f.unit ? `${s}${f.unit}` : s;
}

/** "Nov 17 – 23, 2026" for a run's window in its timezone (with times when it spans at most two days). */
export function windowRange(
  from: string | null | undefined,
  to: string | null | undefined,
  timeZone?: string,
): string | null {
  if (!from || !to) return null;
  const a = new Date(from);
  const b = new Date(new Date(to).getTime() - 1);
  if (Number.isNaN(a.getTime()) || Number.isNaN(b.getTime()) || b < a) return null;
  const short = b.getTime() - a.getTime() <= 2 * 86_400_000;
  const opts: Intl.DateTimeFormatOptions = short
    ? { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit", hourCycle: "h23" }
    : { month: "short", day: "numeric", year: "numeric" };
  try {
    return new Intl.DateTimeFormat("en", { ...opts, timeZone }).formatRange(a, b);
  } catch {
    return new Intl.DateTimeFormat("en", opts).formatRange(a, b);
  }
}
