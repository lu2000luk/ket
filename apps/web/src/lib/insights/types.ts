// The insight AST (02 §10.2) is typed from @ket/api's `insights.query` input; results are typed here from the shapers
// (`Ket.Insights.*` moduledocs), since the OpenAPI output schemas leave series as plain objects.

import type { OpInput } from "@ket/api";
import type { IconSpec } from "@/components/icons/entity-icon";

// results are shared with the table shaper and the server render (15 §6.3)
export type * from "@ket/chart-render/types";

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

/** A saved insight (`ins_`, `insights.get`). `query` is an AST or a SQL insight (`kind: "sql"`, #155). */
export interface SavedInsight {
  id: string;
  project_id: string;
  name: string;
  description: string | null;
  query:
    | InsightQuery
    | ({ kind: "sql" } & Record<string, unknown>)
    | ({ kind: "otel_metric" } & Record<string, unknown>)
    | ({ kind: "ad_spend" } & Record<string, unknown>);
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
