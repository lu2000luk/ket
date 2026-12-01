// Experiment shapes as the experiments Ops return them (05 §8) and the pure helpers the experiment screens share.
import type { IconSpec } from "@/components/icons/entity-icon";

export type ExperimentStatus = "draft" | "running" | "stopped" | "concluded" | "archived";
export const EXPERIMENT_STATUSES: ExperimentStatus[] = [
  "draft",
  "running",
  "stopped",
  "concluded",
  "archived",
];

export interface Analysis {
  engine?: "frequentist" | "bayesian";
  alpha?: number;
  sequential?: boolean;
  cuped?: boolean;
  correction?: "holm" | "bh" | "none";
  difference_type?: "relative" | "absolute";
  [k: string]: unknown;
}

export interface Experiment {
  id: string;
  key: string;
  name: string;
  /** owner item 3n */
  icon?: IconSpec | null;
  hypothesis: string | null;
  flag_key: string | null;
  rule_id: string;
  layer_id: string | null;
  unit: string;
  control_variant: string;
  primary_metric_id: string;
  secondary_metric_ids: string[];
  guardrail_metric_ids: string[];
  analysis: Analysis;
  stop_on_guardrail: boolean;
  holdout_opt_out?: boolean;
  status: ExperimentStatus;
  frozen: { split?: [string, number][]; rollout?: number } | null;
  started_at: string | null;
  stopped_at: string | null;
  stop_reason: string | null;
  analyzed_at: string | null;
  decision: { variant?: string; by?: string; at?: string; comment?: string } | null;
  policy_id?: string | null;
  created_at: string;
  updated_at: string;
}

export interface Metric {
  id: string;
  key: string;
  name: string;
  description: string | null;
  kind: "conversion" | "mean" | "ratio" | "funnel" | "quantile";
  definition: Record<string, unknown>;
  direction: "increase" | "decrease";
  created_at?: string;
}

export interface VariantStat {
  variant: string;
  n: number;
  mean: number;
  effect?: number;
  lift?: number;
  ci?: [number, number];
  cs?: [number, number];
  p?: number;
  p_adjusted?: number;
  significant?: boolean;
  outcome?: "win" | "loss" | "inconclusive";
  chance_to_win?: number | null;
  harm?: { breached?: boolean } | null;
  error?: string | null;
}

export interface MetricResult {
  metric: string;
  key: string;
  role: "primary" | "secondary" | "guardrail";
  direction: "increase" | "decrease";
  type?: string;
  variants: VariantStat[];
}

export interface Banner {
  level: "error" | "warning" | "info";
  code: string;
  message: string;
}

export interface ResultBody {
  control: string;
  srm?: { p: number; ok: boolean; units: Record<string, number> };
  multi_exposed?: number;
  trustworthy?: boolean;
  banners?: Banner[];
  metrics: MetricResult[];
}

export interface Readout {
  verdict:
    | "no_data"
    | "untrustworthy"
    | "guardrail_breached"
    | "ship"
    | "keep_control"
    | "inconclusive";
  recommended_variant: string | null;
  shipped_variant: string | null;
  summary: string;
  computed_at: string | null;
  banners: Banner[];
}

/** The interval a treatment is judged by: the confidence sequence when sequential, else the CI. */
export const intervalOf = (v: VariantStat) => v.cs ?? v.ci;

/** "+6.07 %" for a relative effect 0.0607 (or an absolute one with `relative` false). */
export function formatEffect(x: number | undefined | null, relative = true): string {
  if (x === undefined || x === null || !Number.isFinite(x)) return "—";
  const v = relative ? x * 100 : x;
  const s = `${v > 0 ? "+" : v < 0 ? "−" : ""}${Math.abs(v).toFixed(2)}`;
  return relative ? `${s}%` : s;
}

/** A metric mean: rates as a percentage, other means with up to 3 decimals. */
export function formatMean(x: number, type?: string): string {
  if (!Number.isFinite(x)) return "—";
  return type === "binomial" ? `${(x * 100).toFixed(2)}%` : String(Math.round(x * 1000) / 1000);
}

/** The scale of the CI strip: the widest interval end across treatments, at least ±1 %, symmetric around 0. */
export function intervalScale(stats: VariantStat[]): number {
  const ends = stats.flatMap((v) => intervalOf(v) ?? []).map(Math.abs);
  return Math.max(0.01, ...ends.filter(Number.isFinite)) * 1.1;
}

/** Days between `from` and `to` (default now), at least 0, rounded down. */
export function daysBetween(
  from: string | null,
  to: string | null = null,
  now = Date.now(),
): number {
  if (!from) return 0;
  const end = to ? Date.parse(to) : now;
  return Math.max(0, Math.floor((end - Date.parse(from)) / 86_400_000));
}

/** A key from a name, as the flag create dialog derives one. */
export const keyFromName = (name: string) =>
  name
    .toLowerCase()
    .replace(/[^a-z0-9_.-]+/g, "-")
    .replace(/^[^a-z0-9]+/, "")
    .replace(/-+$/, "")
    .slice(0, 100);
