// Ad spend column maps (22 §9.6): the fields a map fills, which are required, and the edits the column-map editor
// makes. A field maps to a column, a constant, or (table sources only) a SQL expression.
import type { MessageKey } from "@/lib/i18n";

export type FieldSpec = { column: string } | { const: string } | { expr: string };
export type FieldMode = "column" | "const" | "expr" | "none";

export interface ColumnMap {
  preset?: string;
  fields?: Record<string, FieldSpec>;
  decimal?: "." | ",";
  date_format?: string;
  delimiter?: string;
}

export type SourceKind = "upload" | "sheet" | "object_store" | "table";

export const FIELDS = [
  "date",
  "spend",
  "currency",
  "campaign_name",
  "campaign_id",
  "platform",
  "account_id",
  "ad_group_id",
  "ad_group_name",
  "ad_id",
  "impressions",
  "clicks",
  "platform_conversions",
  "platform_conversion_value",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_content",
  "utm_term",
] as const;

export const DATE_FORMATS = [
  "YYYY-MM-DD",
  "MM/DD/YYYY",
  "DD/MM/YYYY",
  "DD.MM.YYYY",
  "YYYY/MM/DD",
  "YYYYMMDD",
] as const;

/** date and spend always; a campaign id or name (the name stands in when the id is unmapped). */
export function isRequired(field: string, map: ColumnMap): boolean {
  if (field === "date" || field === "spend") return true;
  const f = map.fields ?? {};
  if (field === "campaign_name") return !f.campaign_id;
  if (field === "campaign_id") return !f.campaign_name;
  return false;
}

export function modeOf(spec: FieldSpec | undefined): FieldMode {
  if (!spec) return "none";
  if ("column" in spec) return "column";
  if ("const" in spec) return "const";
  return "expr";
}

export function specValue(spec: FieldSpec | undefined): string {
  if (!spec) return "";
  if ("column" in spec) return spec.column;
  if ("const" in spec) return spec.const;
  return spec.expr;
}

/** The map with `field` set to `mode` and `value` (mode none removes it; other keys are kept). */
export function setField(map: ColumnMap, field: string, mode: FieldMode, value: string): ColumnMap {
  const fields = { ...(map.fields ?? {}) };
  if (mode === "none") delete fields[field];
  else if (mode === "column") fields[field] = { column: value };
  else if (mode === "const") fields[field] = { const: value };
  else fields[field] = { expr: value };
  return { ...map, fields };
}

/** The modes a source kind offers (SQL expressions only on table sources). */
export const modesFor = (kind: SourceKind): FieldMode[] =>
  kind === "table" ? ["column", "const", "expr", "none"] : ["column", "const", "none"];

export const fieldLabel = (f: string) => `as.f_${f}` as MessageKey;

export interface MappingPreview {
  input: SourceKind;
  file: string | null;
  rows_read: number;
  valid: number;
  rejected: number;
  rows: Record<string, string | number | null>[];
  errors: { field: string; count: number; samples: { line: number | null; reason: string }[] }[];
  date_range: { from: string; to: string } | null;
  currencies: string[];
  totals: { currency: string; spend: number }[];
  blocking: boolean;
  error: string | null;
}
