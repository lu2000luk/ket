// The insight AST (02 §10.2) is typed from @ket/api's `insights.query` input; results are typed here from the shapers
// (`Ket.Insights.*` moduledocs), since the OpenAPI output schemas leave series as plain objects.

import type { OpInput } from "@ket/api";
import type { IconSpec } from "@/components/icons/entity-icon";

type QueryInput = OpInput<"insights.query">;
export type InsightQuery = Omit<QueryInput, "env_id" | "refresh" | "async" | "wait_ms">;
export type InsightKind = InsightQuery["kind"];
export type InsightSeries = NonNullable<InsightQuery["series"]>[number];
export type InsightFilter = NonNullable<InsightQuery["filters"]>[number];
export type Breakdown = NonNullable<InsightQuery["breakdown"]>;
export type FunnelOptions = NonNullable<InsightQuery["funnel"]>;
export type PathsOptions = NonNullable<InsightQuery["paths"]>;
export type PathPoint = NonNullable<PathsOptions["start"]>;
export type RetentionOptions = NonNullable<InsightQuery["retention"]>;
export type CorrelationOptions = NonNullable<InsightQuery["correlation"]>;
export type TimeHeatmapOptions = NonNullable<InsightQuery["time_heatmap"]>;
export type HeatmapSegmentSpec = NonNullable<TimeHeatmapOptions["segments"]>[number];
export type Interval = NonNullable<InsightQuery["interval"]>;
export type DateRange = InsightQuery["date_range"];

/** `meta` of every insight result (02 §10.1, §10.8). */
export interface QueryMeta {
  query_ms?: number;
  rows_read?: number;
  bytes_read?: number;
  plans?: string[];
  rollup?: string | null;
  sampled?: number | null;
  auto_sampled?: boolean;
  cached?: boolean;
  computed_at?: string | null;
}

/** One bucket; `ts` is epoch seconds (uPlot's native x unit). */
export interface Point {
  bucket: string;
  ts: number;
  value: number | null;
}

export interface TrendSeries {
  series: number;
  label: string;
  event: string;
  math: string;
  breakdown: string | null;
  total: number | null;
  data: Point[];
}

export interface TrendsResult {
  kind: "trends";
  interval: string;
  timezone: string;
  series: TrendSeries[];
  formula: { label: string; breakdown: string | null; data: Point[] }[] | null;
  compare: TrendSeries[] | null;
  meta: QueryMeta;
}

export interface FunnelStep {
  step: number;
  event: string;
  label: string;
  count: number;
  conversion_rate: number | null;
  step_conversion_rate: number | null;
  drop_off: number;
  avg_time_to_convert: number | null;
  median_time_to_convert: number | null;
}

export interface FunnelSteps {
  breakdown: string | null;
  steps: FunnelStep[];
}

export interface TimeToConvert {
  from_step: number | null;
  to_step: number | null;
  users: number;
  average: number | null;
  median: number | null;
  bins: { from: number; to: number; users: number }[];
}

export interface FunnelTrend {
  breakdown: string | null;
  from_step: number | null;
  to_step: number | null;
  data: {
    bucket: string;
    ts: number;
    entered: number;
    converted: number;
    conversion_rate: number | null;
  }[];
}

export interface FunnelResult {
  kind: "funnel";
  order: string;
  viz: string | null;
  window: { value: number; unit: string };
  timezone: string;
  results?: FunnelSteps[];
  time_to_convert?: TimeToConvert;
  trends?: FunnelTrend[];
  compare?: FunnelSteps[] | TimeToConvert | FunnelTrend[] | null;
  meta: QueryMeta;
}

export interface RetentionCell {
  period: number;
  from: number;
  to: number;
  users: number | null;
  pct: number | null;
  incomplete: boolean;
}

export interface RetentionCohort {
  cohort: string;
  ts: number;
  size: number;
  breakdown: string | null;
  data: RetentionCell[];
}

export interface RetentionAverage {
  data: {
    period: number;
    users: number;
    size: number;
    pct: number | null;
    weighted_pct: number | null;
  }[];
}

export interface RetentionResult {
  kind: "retention";
  interval: string;
  timezone: string;
  retention_type: string;
  periods: number;
  cumulative: boolean | null;
  brackets: number[] | null;
  start_event: string;
  return_event: string;
  cohorts: RetentionCohort[];
  average: RetentionAverage;
  breakdowns: { breakdown: string; cohorts: RetentionCohort[]; average: RetentionAverage }[] | null;
  meta: QueryMeta;
}

export interface StickinessSeries {
  series: number;
  label: string;
  event: string;
  breakdown: string | null;
  total: number;
  data: { intervals: number; users: number }[];
}

export interface StickinessResult {
  kind: "stickiness";
  interval: string;
  timezone: string;
  intervals: number;
  series: StickinessSeries[];
  compare: StickinessSeries[] | null;
  meta: QueryMeta;
}

export interface LifecyclePoint {
  bucket: string;
  ts: number;
  new: number;
  returning: number;
  resurrecting: number;
  dormant: number;
  incomplete: boolean;
}

export interface LifecycleSeries {
  series: number;
  label: string;
  event: string;
  breakdown: string | null;
  data: LifecyclePoint[];
}

export interface LifecycleResult {
  kind: "lifecycle";
  interval: string;
  timezone: string;
  series: LifecycleSeries[];
  compare: LifecycleSeries[] | null;
  meta: QueryMeta;
}

export interface PathNode {
  type: "event" | "page" | "screen" | "other";
  name: string;
}

export interface PathsResult {
  kind: "paths";
  timezone: string;
  steps: number;
  nodes: { level: number; node: PathNode; count: number; drop_off: number; continued: number }[];
  edges: { level: number; source: PathNode; target: PathNode; count: number }[];
  meta: QueryMeta;
}

export interface CorrelationRow {
  event?: string;
  scope?: string;
  prop?: string;
  value?: string;
  converted: number;
  dropped: number;
  odds_ratio: number;
  p_value: number;
  correlation: "success" | "failure" | "neutral";
  breakdown: string | null;
}

export interface CorrelationResult {
  kind: "funnel_correlation";
  correlation_type: "events" | "properties" | "user_properties";
  converted: number;
  dropped: number;
  results: CorrelationRow[];
  breakdowns: { breakdown: string; converted: number; dropped: number }[] | null;
  meta: QueryMeta;
}

/** A row or column key: ISO weekday, day of month or hour (numbers), or an ISO date (`date_hour` rows, `calendar`
 * columns = the weeks' Mondays; SQL calendar keys are free text). */
export type HeatmapKey = number | string;

/** Summary facts of one segment (`Ket.Insights.TimeHeatmap.summary/4`, 15 §3.6); the client phrases them. */
export interface HeatmapSummary {
  kind: "sparse" | "flat" | "weekday_band" | "weekend" | "peak" | "peak_day";
  row?: HeatmapKey;
  col?: HeatmapKey;
  value?: number;
  share?: number;
  /** first and last hour of the busy run (inclusive, may wrap midnight) */
  band?: [number, number];
  date?: string;
}

export interface HeatmapSegment {
  key: string;
  label: string | null;
  /** [row, col, value]; zero cells left out */
  cells: [HeatmapKey, HeatmapKey, number][];
  row_totals: [HeatmapKey, number][] | null;
  col_totals: [HeatmapKey, number][] | null;
  total: number;
  summary: HeatmapSummary | null;
}

export type HeatmapAxes = "weekday_hour" | "monthday_hour" | "date_hour" | "calendar";

/** `kind: time_heatmap` (15 §3.5); SQL insights with a `time_heatmap` viz get the same shape (`meta.source: sql`). */
export interface TimeHeatmapResult {
  kind: "time_heatmap";
  axes: HeatmapAxes;
  aggregate?: "sum" | "average";
  timezone?: string;
  week_start?: TimeHeatmapOptions["week_start"];
  scale?: TimeHeatmapOptions["scale"];
  weekend?: number[];
  rows: HeatmapKey[];
  cols: HeatmapKey[];
  segments: HeatmapSegment[];
  meta: QueryMeta & {
    timezone?: string;
    timezone_source?: "viewer" | "project" | "zone";
    project_timezone?: string;
    aggregate?: string;
    source?: "sql";
    totals?: "sum";
  };
}

export type InsightResult =
  | TimeHeatmapResult
  | TrendsResult
  | FunnelResult
  | RetentionResult
  | StickinessResult
  | LifecycleResult
  | PathsResult
  | CorrelationResult;

/** A saved insight (`ins_`, `insights.get`). `query` is an AST or a SQL insight (`kind: "sql"`, #155). */
export interface SavedInsight {
  id: string;
  project_id: string;
  name: string;
  description: string | null;
  query: InsightQuery | ({ kind: "sql" } & Record<string, unknown>);
  view_name: string | null;
  /** owner item 3n */
  icon?: IconSpec | null;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

/** `progress` of a running async query (`insights.query_result`). */
export interface QueryProgress {
  elapsed_ms?: number;
  read_rows?: number;
  total_rows_approx?: number;
  fraction?: number;
}
