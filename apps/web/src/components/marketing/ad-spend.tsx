// Ad spend pages (22 §10, #423: `/attribution/spend`, sources, mapping, settings): the shared tabs, report types and
// formatting. Money comes in major units of the env's reporting currency; ROAS is a ratio shown as "4.2×".
import { fmtMicros } from "@/components/charts/format";
import { MODELS } from "@/components/marketing/attribution";
import { label } from "@/components/marketing/shared";
import type { Crumb, PageTab } from "@/components/page";
import { formatNumber, type MessageKey, t } from "@/lib/i18n";

export const SPEND_GROUPS = [
  "campaign",
  "platform",
  "channel",
  "channel_source",
  "source",
  "ad_group",
  "ad",
  "utm_medium",
  "utm_content",
  "utm_term",
] as const;
export const SPEND_SPLITS = ["none", "platform", "campaign"] as const;
export const SPEND_RANGES = ["7d", "30d", "90d"] as const;
export const SPEND_MODELS = MODELS;

export interface SpendSearch {
  range?: (typeof SPEND_RANGES)[number];
  model?: (typeof SPEND_MODELS)[number];
  by?: (typeof SPEND_GROUPS)[number];
  split?: (typeof SPEND_SPLITS)[number];
  compare?: "previous";
  tests?: "include";
}

export function parseSpendSearch(s: Record<string, unknown>): SpendSearch {
  const out: SpendSearch = {};
  const pick = <K extends keyof SpendSearch>(k: K, list: readonly string[]) => {
    if (list.includes(s[k] as string)) out[k] = s[k] as SpendSearch[K];
  };
  pick("range", SPEND_RANGES);
  pick("model", SPEND_MODELS);
  pick("by", SPEND_GROUPS);
  pick("split", SPEND_SPLITS);
  pick("compare", ["previous"]);
  pick("tests", ["include"]);
  return out;
}

/** The top bar path of the four ad spend tabs: Attribution › Ad spend. */
export const spendCrumbs = (base: string): Crumb[] => [
  { label: t("mk.attribution"), href: `${base}/attribution` },
  { label: t("mk.ad_spend") },
];

export function spendTabs(base: string): PageTab[] {
  const b = `${base}/attribution/spend`;
  return [
    { label: t("mk.spend_report"), href: b, exact: true },
    { label: t("mk.spend_sources"), href: `${b}/sources` },
    { label: t("mk.spend_mapping"), href: `${b}/mapping` },
    { label: t("as.audit"), href: `${b}/audit` },
    { label: t("mk.spend_settings"), href: `${b}/settings` },
  ];
}

export interface GoalMetrics {
  conversions: number | null;
  value?: number | null;
  cost_per_conversion: number | null;
}

export interface SpendMetrics {
  spend: number | null;
  impressions?: number | null;
  clicks?: number | null;
  goals: Record<string, GoalMetrics>;
  revenue: number | null;
  roas: number | null;
  cost_per_customer: number | null;
  reported_conversions?: number | null;
  reported_value?: number | null;
  reported_roas?: number | null;
  reported_cost_per_conversion?: number | null;
}

export interface SpendRow extends SpendMetrics {
  key: string;
  label: string;
  platform?: string | null;
  campaign?: string | null;
  campaign_id?: string | null;
  none?: string;
  previous?: SpendMetrics;
  change?: Record<string, unknown>;
}

export interface SpendGoal {
  key: string;
  name: string;
  kind: string;
  revenue: boolean;
  customer: boolean;
}

export interface SpendPoint {
  date: string;
  split: string | null;
  spend: number | null;
  goals: Record<string, GoalMetrics>;
  revenue: number | null;
  roas: number | null;
}

export interface SpendReport {
  model: string;
  group_by: string;
  split_by: string;
  timezone: string;
  currency: string;
  goals: SpendGoal[];
  kpis: string[];
  rows: SpendRow[];
  unattributed: (SpendMetrics & { previous?: SpendMetrics }) | null;
  unpaid: (SpendMetrics & { previous?: SpendMetrics }) | null;
  totals: SpendMetrics & { previous?: SpendMetrics };
  series: SpendPoint[];
  coverage: number | null;
  coverage_target: number;
  truncated: boolean;
}

export interface SpendSettings {
  source_aliases: Record<string, string[]>;
  default_aliases: Record<string, string[]>;
  aliases_customized: boolean;
  goals: Record<string, unknown>[];
  kpis: string[];
  match_coverage_target: number;
  filter_test_accounts: boolean;
  test_account_filters: Record<string, unknown>[];
}

export interface CampaignMap {
  id: string;
  name?: string | null;
  source_id?: string | null;
  platform?: string | null;
  campaign_id?: string | null;
  campaign_pattern?: string | null;
  utm_source?: string | null;
  utm_medium?: string | null;
  utm_campaign?: string | null;
  utm_id?: string | null;
  enabled: boolean;
  created_by?: string;
  inserted_at?: string;
}

/** Money in major units of `currency`. */
export const money = (v: number | null | undefined, currency: string) =>
  v == null ? "—" : fmtMicros(Math.round(v * 1e6), currency);

export const roas = (v: number | null | undefined) =>
  v == null ? "—" : `${v.toLocaleString("en", { maximumFractionDigits: 2 })}×`;

export const count = (v: number | null | undefined) => (v == null ? "—" : formatNumber(v));

/** A platform's name ("google_ads" → "Google Ads"); unknown platforms as sent. */
export const platformName = (p: string | null | undefined) => label("platform", p);

/** The KPI keys the settings accept, for a report's goals. */
export function kpiOptions(goals: { key: string; name?: string }[]): string[] {
  return [
    "spend",
    "revenue",
    "roas",
    "cost_per_customer",
    ...goals.flatMap((g) => [`conversions:${g.key}`, `cost_per_conversion:${g.key}`]),
    "impressions",
    "clicks",
    "reported_conversions",
    "reported_value",
    "reported_roas",
    "reported_cost_per_conversion",
  ];
}

/** The label of a KPI key (goal KPIs name their goal). */
export function kpiLabel(key: string, goals: { key: string; name: string }[]): string {
  const [base, goal] = key.split(":");
  const name = goals.find((g) => g.key === goal)?.name ?? goal;
  return goal
    ? t(`mk.kpi_${base}` as MessageKey, { goal: name })
    : t(`mk.kpi_${base}` as MessageKey);
}

/** A KPI's value in `m`, its formatter and whether higher is better. */
export function kpiValue(
  key: string,
  m: SpendMetrics | undefined,
  currency: string,
): { value: number | null; format: (n: number) => string; higher: boolean } {
  const [base, goal] = key.split(":");
  const cash = (n: number) => money(n, currency);
  if (!m) return { value: null, format: cash, higher: true };
  switch (base) {
    case "conversions":
      return { value: m.goals[goal]?.conversions ?? null, format: formatNumber, higher: true };
    case "cost_per_conversion":
      return { value: m.goals[goal]?.cost_per_conversion ?? null, format: cash, higher: false };
    case "roas":
    case "reported_roas":
      return { value: (m[base] as number | null) ?? null, format: (n) => roas(n), higher: true };
    case "impressions":
    case "clicks":
    case "reported_conversions":
      return { value: (m[base] as number | null) ?? null, format: formatNumber, higher: true };
    case "cost_per_customer":
    case "reported_cost_per_conversion":
      return { value: (m[base] as number | null) ?? null, format: cash, higher: false };
    default:
      return {
        value: (m[base as keyof SpendMetrics] as number | null) ?? null,
        format: cash,
        higher: base !== "spend",
      };
  }
}
