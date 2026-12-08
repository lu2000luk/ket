// Broadcast composer and run page data (22 §3–§8, #417–#421): the `broadcast` block of a broadcast's draft, runs,
// stats, the estimate and audience lists, plus the pure helpers the composer and its tests share.
import { fmtPct, fmtRatio } from "@/components/charts/format";
import type { Broadcast, Channel } from "@/lib/marketing";

/** Fractions are parts of 100 000 (22 §3). */
export const PARTS = 100_000;
export const MAX_VARIANTS = 8;

export interface Rule {
  prop: string;
  op: string;
  value?: unknown;
}

export type Part = { cohort: string } | { list: string } | { filter: Rule[] };
export type PartKind = "cohort" | "list" | "filter";

export interface Audience {
  include: Part[];
  match: "any" | "all";
  exclude: Part[];
  where?: string | null;
  limit?: number | null;
  sample_seed?: string | null;
}

export interface ChannelSpec {
  channel: Channel;
  connection?: string;
  topic?: string;
}

export interface Content {
  template?: string;
  vars?: Record<string, unknown>;
  locale?: string;
  /** in-app: a message key or a survey */
  message?: string;
  survey?: string;
}

export interface Variant {
  key: string;
  name?: string;
  weight: number;
  content: Partial<Record<Channel, Content>>;
}

export type AbMode = "off" | "split" | "test_then_winner";
export type Metric = "open_rate" | "click_rate" | "goal_rate" | "revenue_per_recipient";
export type Guardrail = "unsubscribe_rate" | "complaint_rate" | "bounce_rate";
export type Fallback = "best_observed" | "control" | "manual";
export type TimeMode = "absolute" | "recipient_local" | "sto";

export interface Ab {
  mode: AbMode;
  test_fraction?: number;
  metric?: Metric;
  decide_after_ms?: number;
  min_per_variant?: number;
  threshold?: number;
  guardrails?: Guardrail[];
  fallback?: Fallback;
  reuse_winner?: boolean;
}

export interface ScheduleBlock {
  time: TimeMode;
  sto?: { window_ms?: number; min_signals?: number; fallback?: "audience_best" | "at" };
  throttle_per_min?: number | null;
}

export interface Goal {
  event: string;
  where?: string | null;
  within_ms?: number;
  revenue?: string;
}

export interface Block {
  audience: Audience;
  channels: ChannelSpec[];
  delivery: "first_reachable" | "all";
  variants: Variant[];
  ab: Ab;
  holdout: { fraction: number };
  schedule: ScheduleBlock;
  goal: Goal | null;
}

export const METRICS: Metric[] = ["click_rate", "open_rate", "goal_rate", "revenue_per_recipient"];
export const GUARDRAILS: Guardrail[] = ["unsubscribe_rate", "complaint_rate", "bounce_rate"];
export const FALLBACKS: Fallback[] = ["best_observed", "control", "manual"];
export const TIME_MODES: TimeMode[] = ["absolute", "recipient_local", "sto"];
export const HOUR_MS = 3_600_000;

/** The server's A/B defaults (Ket.Messaging.Broadcasts.Block), shown before the member changes them. */
export const AB_DEFAULTS = {
  test_fraction: 20_000,
  metric: "click_rate" as Metric,
  decide_after_ms: 4 * HOUR_MS,
  min_per_variant: 500,
  threshold: 0.95,
  guardrails: ["unsubscribe_rate", "complaint_rate"] as Guardrail[],
  fallback: "best_observed" as Fallback,
};

export function defaultBlock(): Block {
  return {
    audience: { include: [], match: "any", exclude: [] },
    channels: [{ channel: "email" }],
    delivery: "first_reachable",
    variants: [{ key: "a", name: "A", weight: PARTS, content: {} }],
    ab: { mode: "off" },
    holdout: { fraction: 0 },
    schedule: { time: "absolute" },
    goal: null,
  };
}

/**
 * The block of a broadcast's draft: its `broadcast` block, or one built from a one-send shortcut (#118: a cohort, a
 * template, a channel and a topic), so every broadcast opens in the composer.
 */
export function blockOf(b: Broadcast): Block {
  const d = b.draft as {
    broadcast?: Partial<Block>;
    nodes?: Record<string, Record<string, unknown>>;
  };
  const base = defaultBlock();
  if (d.broadcast) {
    const x = d.broadcast;
    return {
      ...base,
      ...x,
      audience: { ...base.audience, ...x.audience },
      ab: { ...base.ab, ...x.ab },
      holdout: { fraction: x.holdout?.fraction ?? 0 },
      schedule: { ...base.schedule, ...x.schedule },
      variants: x.variants?.length ? x.variants : base.variants,
      channels: x.channels?.length ? x.channels : base.channels,
      goal: x.goal ?? null,
    };
  }
  const send = Object.values(d.nodes ?? {}).find((n) => n.type === "send") as
    | { template?: string; channel?: Channel; topic?: string; connection?: string }
    | undefined;
  const channel = send?.channel ?? "email";
  return {
    ...base,
    audience: { ...base.audience, include: b.cohort ? [{ cohort: b.cohort }] : [] },
    channels: [
      {
        channel,
        ...(send?.topic ? { topic: send.topic } : {}),
        ...(send?.connection ? { connection: send.connection } : {}),
      },
    ],
    variants: [
      {
        key: "a",
        name: "A",
        weight: PARTS,
        content: send?.template ? { [channel]: { template: send.template } } : {},
      },
    ],
  };
}

export const partKind = (p: Part): PartKind =>
  "cohort" in p ? "cohort" : "list" in p ? "list" : "filter";

/** n integer weights adding up to exactly 100 000 (the first ones take the remainder). */
export function evenWeights(n: number): number[] {
  const base = Math.floor(PARTS / n);
  const rest = PARTS - base * n;
  return Array.from({ length: n }, (_, i) => base + (i < rest ? 1 : 0));
}

/** The next free variant key: a, b, c, … */
export function nextKey(variants: Variant[]): string {
  const used = new Set(variants.map((v) => v.key));
  for (let i = 0; i < 26; i++) {
    const k = String.fromCharCode(97 + i);
    if (!used.has(k)) return k;
  }
  return `v${variants.length + 1}`;
}

/** Adds a variant (copying the last one's content) and splits the weights evenly. */
export function addVariant(b: Block): Block {
  const last = b.variants[b.variants.length - 1];
  const key = nextKey(b.variants);
  const variants = [
    ...b.variants,
    { key, name: key.toUpperCase(), weight: 0, content: structuredClone(last?.content ?? {}) },
  ];
  const w = evenWeights(variants.length);
  const ab: Ab = b.ab.mode === "off" ? { ...b.ab, mode: "split" } : b.ab;
  return { ...b, ab, variants: variants.map((v, i) => ({ ...v, weight: w[i] })) };
}

export function removeVariant(b: Block, key: string): Block {
  const rest = b.variants.filter((v) => v.key !== key);
  const w = evenWeights(rest.length);
  const ab: Ab = rest.length < 2 ? { ...b.ab, mode: "off" } : b.ab;
  return { ...b, ab, variants: rest.map((v, i) => ({ ...v, weight: w[i] })) };
}

/** Switches the A/B mode, filling the test fraction for test-then-winner (the server's default 20 %). */
export function setMode(b: Block, mode: AbMode): Block {
  const ab: Ab =
    mode === "test_then_winner"
      ? { ...b.ab, mode, test_fraction: b.ab.test_fraction || AB_DEFAULTS.test_fraction }
      : { ...b.ab, mode, test_fraction: undefined };
  return { ...b, ab };
}

export type Issue = { field: string; key: string; vars?: Record<string, string | number> };

/**
 * What stops the block from publishing, checked like the server (Block.check): an audience part, weights adding up
 * to 100 000, test + holdout at most 100 000, content for every channel of every variant. Message keys under `bc.`.
 */
export function blockIssues(b: Block): Issue[] {
  const out: Issue[] = [];
  if (b.audience.include.length === 0) out.push({ field: "audience", key: "bc.issue_audience" });
  for (const p of [...b.audience.include, ...b.audience.exclude])
    if ("filter" in p && p.filter.some((r) => !r.prop))
      out.push({ field: "audience", key: "bc.issue_filter" });
  if (b.channels.length === 0) out.push({ field: "channels", key: "bc.issue_channels" });
  const sum = b.variants.reduce((s, v) => s + (v.weight || 0), 0);
  if (b.variants.length > 1 && sum !== PARTS)
    out.push({ field: "variants", key: "bc.issue_weights" });
  if (b.ab.mode === "test_then_winner" && b.variants.length < 2)
    out.push({ field: "ab", key: "bc.issue_two_variants" });
  if (
    (b.ab.mode === "test_then_winner" ? (b.ab.test_fraction ?? 0) : 0) + b.holdout.fraction >
    PARTS
  )
    out.push({ field: "holdout", key: "bc.issue_fractions" });
  for (const v of b.variants)
    for (const c of b.channels) {
      const x = v.content[c.channel];
      const ok = c.channel === "in_app" ? !!(x?.message || x?.survey) : !!x?.template;
      if (!ok)
        out.push({
          field: `variants.${v.key}.${c.channel}`,
          key: "bc.issue_content",
          vars: { variant: v.name || v.key.toUpperCase(), channel: c.channel },
        });
    }
  return out;
}

/** "20%" of parts of 100 000 (the locale's percent, like every other rate in the app). */
export const pctOf = (parts: number | null | undefined) => fmtPct(((parts ?? 0) / PARTS) * 100);

/** A rate (0–1) as a percent with one decimal. */
export const ratePct = (r: number | null | undefined) => (r == null ? "—" : fmtRatio(r));

// --- server shapes --------------------------------------------------------------------------------------------------

export type RunStatus =
  | "planning"
  | "scheduled"
  | "sending"
  | "deciding"
  | "waiting_for_winner"
  | "paused"
  | "completed"
  | "cancelled"
  | "failed"
  | "empty";

export const RUN_TONE: Record<string, "success" | "warning" | "error" | "info" | "neutral"> = {
  planning: "info",
  planned: "info",
  scheduled: "info",
  sending: "info",
  deciding: "warning",
  waiting_for_winner: "warning",
  paused: "warning",
  completed: "success",
  cancelled: "neutral",
  failed: "error",
  empty: "neutral",
};

export interface Run {
  id: string;
  run: number;
  version: number;
  status: RunStatus;
  paused_from: string | null;
  at: string;
  mode: AbMode | null;
  counts: {
    recipients?: number;
    phases?: Record<string, number>;
    variants?: Record<string, number>;
  };
  phase: string | null;
  winner: string | null;
  winner_reason: "auto" | "fallback" | "manual" | "reused" | null;
  decision: {
    metric?: string;
    threshold?: number;
    reason?: string;
    waiting?: string;
    excluded?: string[];
    variants?: Record<
      string,
      { rate: number; recipients: number; delivered: number; prob_best: number | null }
    >;
  } | null;
  error: string | null;
  planned_at: string | null;
  test_sent_at: string | null;
  decide_at: string | null;
  completed_at: string | null;
  cancelled_at: string | null;
  created_at: string;
}

export interface Measures {
  key?: string | null;
  name?: string | null;
  recipients?: number;
  sent: number;
  delivered: number;
  failed?: number;
  opens: number;
  opens_total?: number;
  machine_opens?: number;
  clicks: number;
  clicks_total?: number;
  bounces_hard?: number;
  bounces_soft?: number;
  complaints?: number;
  unsubscribes?: number;
  open_rate: number;
  open_rate_ci?: [number, number] | null;
  click_rate: number;
  click_rate_ci?: [number, number] | null;
  click_to_open_rate?: number;
  bounce_rate?: number;
  complaint_rate?: number;
  unsubscribe_rate?: number;
  goals?: number;
  goal_rate?: number;
  goal_rate_ci?: [number, number] | null;
  revenue?: number;
  revenue_per_recipient?: number;
  metric?: string;
  prob_best?: number;
}

export interface Stats {
  run_id: string;
  status: string;
  winner: string | null;
  group_by: "variant" | "channel";
  machine_opens_included: boolean;
  recipients: number;
  holdout: number;
  totals: Measures;
  groups: Measures[];
  links: {
    variant: string;
    index: number;
    url: string | null;
    clicks: number;
    unique_clicks: number;
    share: number;
  }[];
  suppressed: Record<string, number>;
  unsubscribes_by: { topic: string | null; source: string; count: number }[];
  goal: { event: string; within_ms: number; revenue: string; where_applied: boolean } | null;
  lift: {
    holdout_recipients: number;
    holdout_goal_rate: number;
    sent_goal_rate: number;
    lift: number | null;
    lift_ci: [number, number] | null;
    prob_positive: number;
    incremental_conversions: number;
    incremental_revenue: number;
  } | null;
  series: {
    at: string;
    interval: "hour" | "day";
    sent: number;
    delivered: number;
    opens: number;
    clicks: number;
    unsubscribes: number;
    bounces: number;
  }[];
  prob_series?: { at: string; probs: Record<string, number> }[];
}

export interface ChannelReach {
  channel: string;
  connection: string | null;
  reachable: number;
  interval: [number, number];
  rate: number;
  suppressed: { reason: string; recipients: number; rate: number }[];
}

export interface BlockEstimate {
  audience: number;
  parts: { include: number[]; exclude: number[] };
  sample: number;
  delivery: "first_reachable" | "all";
  channels: ChannelReach[];
  first_reachable: { channel: string; recipients: number; rate: number }[] | null;
  split: {
    mode: AbMode;
    holdout: number;
    test: number;
    remainder: number;
    variants: { key: string; recipients: number }[];
  };
  eta_seconds: number;
}

export type IdKind = "email" | "phone" | "app_user_id" | "anonymous_id" | "user_id";
export const ID_KINDS: IdKind[] = ["email", "phone", "app_user_id", "anonymous_id", "user_id"];

export interface ListImport {
  id?: string;
  status?: "awaiting_upload" | "queued" | "running" | "done" | "failed";
  source?: string;
  rows?: number;
  matched?: number;
  unmatched?: number;
  invalid?: number;
  duplicates?: number;
  created?: number;
  members?: number;
  error?: string | null;
  queued_at?: string;
  finished_at?: string | null;
}

export interface AudienceList {
  id: string;
  env_id: string;
  name: string;
  description: string | null;
  source: "upload" | "url";
  url: string | null;
  refresh_s: number | null;
  next_refresh_at: string | null;
  id_column: string | null;
  id_kind: IdKind;
  columns: string[];
  parse: Record<string, unknown>;
  default_region: string | null;
  unmatched_policy: "skip" | "create_profiles";
  consent_basis: string | null;
  size: number;
  status: "empty" | "importing" | "ready" | "failed";
  import: ListImport | null;
  created_at: string;
  updated_at: string;
}

export interface ListPreview {
  format: "csv" | "xlsx";
  encoding: string;
  delimiter: string | null;
  header: boolean;
  columns: string[];
  rows: (string | null)[][];
  suggested_id_column: string | null;
  suggested_id_kind: IdKind;
}

/** A file as the upload Op takes it: CSV as text, XLSX as base64. */
export async function fileContent(
  file: File,
): Promise<{ content: string; encoding: "utf8" | "base64" }> {
  if (!/\.xlsx$/i.test(file.name)) return { content: await file.text(), encoding: "utf8" };
  const bytes = new Uint8Array(await file.arrayBuffer());
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000)
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return { content: btoa(bin), encoding: "base64" };
}

/** Largest file sent inline through the Op; bigger ones go through the presigned upload link. */
export const INLINE_MAX = 8 * 1024 * 1024;

/** JSON with sorted keys: equal blocks compare equal whatever key order the database kept. */
export function stableJson(v: unknown): string {
  return JSON.stringify(v, (_k, x) =>
    x && typeof x === "object" && !Array.isArray(x)
      ? Object.fromEntries(
          Object.keys(x)
            .sort()
            .map((k) => [k, x[k]]),
        )
      : x,
  );
}
