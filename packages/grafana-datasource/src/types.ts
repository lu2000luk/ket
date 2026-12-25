import type { DataQuery, DataSourceJsonData } from "@grafana/data";

export type QueryType = "insight" | "ketql" | "annotations";
export type Format = "time_series" | "table" | "long";
export type ParamValue = string | string[];

/** One query as Grafana saves it; the Go backend reads the same names (pkg/plugin/datasource.go). */
export interface KetQuery extends DataQuery {
  queryType?: QueryType;
  insightId?: string;
  /** shown in the picker while the list is not loaded; never sent to Ket */
  insightName?: string;
  ketql?: string;
  params?: Record<string, ParamValue>;
  format?: Format;
  timezone?: string;
  kinds?: string[];
  tags?: string[];
  search?: string;
  /** also annotations of single Ket dashboards and insights */
  allScopes?: boolean;
  limit?: number;
}

/** Zero or absent numbers mean the backend's default (pkg/plugin/settings.go). */
export interface KetOptions extends DataSourceJsonData {
  envId?: string;
  projectId?: string;
  timeout?: number;
  maxResponseMB?: number;
  maxConcurrentQueries?: number;
  tlsSkipVerify?: boolean;
  tlsAuthWithCACert?: boolean;
}

export interface KetSecrets {
  apiKey?: string;
  tlsCACert?: string;
}

export interface Insight {
  id: string;
  name: string;
  kind: string;
  params: { name: string; type: string; default: unknown }[];
}

/** The answer of Ket's `sql.schema`. */
export interface Schema {
  views: { name: string; columns: { name: string; type: string }[] }[];
  properties: { scope: string; key: string; type: string }[];
}

export const ANNOTATION_KINDS = [
  "manual",
  "deploy",
  "release",
  "flag",
  "experiment",
  "incident",
  "broadcast",
  "script_deploy",
  "ai_routing",
  "infra",
  "grafana",
  "api",
];

export const EXAMPLE_KETQL = `SELECT toStartOfHour(timestamp) AS time, count() AS events
FROM events
WHERE timestamp >= {date_from} AND timestamp < {date_to}
GROUP BY time
ORDER BY time`;
