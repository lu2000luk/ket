// AI proxy observability pages (08 §2.5 "AI", OXU-344 part 2): the Op shapes the pages read (ai_requests.*,
// ai_spend.*, ai_conversations.*, ai_satisfaction.*, ai_prompts.*, ai_playground.run, ai_eval*.*, ai_files.*,
// ai_batches.*, ai_jobs.*, ai_status.get, ai_endpoints.list) and the pure helpers behind them.
import type { Columns } from "@/components/charts/data";
import type { DatasetJob, DatasetOrigin } from "@/lib/datasets";
import { locale } from "@/lib/i18n";

export interface Usage {
  input?: number;
  output?: number;
  reasoning?: number;
  cache_read?: number;
  cache_write_5m?: number;
  cache_write_1h?: number;
  audio_seconds_in?: number;
  audio_seconds_out?: number;
}

export interface AiRequest {
  id: string;
  ts?: string;
  status?: string;
  http_status?: number;
  error_code?: string | null;
  /** The provider's own error message (secrets scrubbed). */
  error_message?: string | null;
  requested_model?: string;
  upstream_model?: string;
  alias?: string | null;
  alias_id?: string | null;
  provider_id?: string | null;
  provider_slug?: string;
  api_type?: string;
  model_kind?: string;
  ingress_format?: string;
  egress_format?: string;
  stream?: boolean;
  usage?: Usage;
  usage_estimated?: boolean;
  cost_micros?: number;
  upstream_cost_micros?: number | null;
  provider_cost_micros?: number;
  insured?: boolean;
  latency_ms?: number;
  ttft_ms?: number;
  ket_overhead_us?: number;
  attempts?: number;
  route_reason?: string;
  abort_action?: string | null;
  finish_reason?: string | null;
  key_id?: string | null;
  key_kind?: string;
  user_id?: string | null;
  app_user_id?: string | null;
  app?: string | null;
  client?: string | null;
  conversation_id?: string | null;
  message_id?: string | null;
  trace_id?: string | null;
  log_level?: "metadata" | "full";
  log_level_source?: string;
  has_body?: boolean;
  properties?: Record<string, unknown>;
}

export interface AiBody {
  masked?: boolean;
  redactions?: Record<string, unknown>;
  request?: unknown;
  response?: unknown;
  response_kind?: "json" | "sse";
}

export interface SpendWindow {
  cost_micros?: number;
  requests?: number;
  tokens?: number;
  window_start?: string;
}

export interface SpendRow extends SpendWindow {
  group?: string | null;
}

export interface Conversation {
  id: string;
  external_id?: string | null;
  user_id?: string | null;
  first_seen_at?: string;
  last_seen_at?: string;
  ended_at?: string | null;
  turns?: number;
  /** null when derived from the request log */
  messages?: number | null;
  model_override?: string | null;
  effort_override?: string | null;
  params_override?: Record<string, unknown>;
  metadata?: Record<string, unknown>;
  usage?: {
    input_tokens?: number;
    output_tokens?: number;
    cache_read_tokens?: number;
    cache_write_tokens?: number;
    tokens?: number;
    cost_micros?: number;
  };
  /** false: derived from the request log ("Store conversations" off) */
  stored?: boolean;
  identified_by?: "explicit" | "cache_key" | "history" | null;
  /** the target it is pinned to (its last turn's) */
  provider_id?: string | null;
  provider?: string | null;
  upstream_model?: string | null;
  key_id?: string | null;
  alias_id?: string | null;
  /** turns that read the provider's prompt cache */
  cache_hits?: number;
  cache_savings_micros?: number | null;
}

/** ai_spend.cache: prompt-cache effect of one alias / provider / model. */
export interface CacheRow {
  group?: string | null;
  requests?: number;
  cache_hits?: number;
  input_tokens?: number;
  cache_read_tokens?: number;
  cache_write_tokens?: number;
  savings_micros?: number;
  cost_micros?: number;
}

/** Share of prompt tokens read from the cache (null without prompt tokens). */
export function tokenHitRatio(r: CacheRow): number | null {
  const prompt = (r.input_tokens ?? 0) + (r.cache_read_tokens ?? 0) + (r.cache_write_tokens ?? 0);
  return prompt > 0 ? (r.cache_read_tokens ?? 0) / prompt : null;
}

export interface SatGroup {
  key?: string | null;
  messages?: number;
  mean_score?: number | null;
  labelled?: number;
  mean_label?: number | null;
  predicted_ratings?: number[];
  copy_rate?: number;
  regenerate_rate?: number;
  abandon_rate?: number;
  coverage?: number;
}

export interface SatSummary {
  from?: string;
  to?: string;
  groups?: SatGroup[];
  worst_conversations?: {
    conversation_id?: string;
    mean_score?: number | null;
    messages?: number;
  }[];
}

export interface Estimate {
  message_id?: string;
  conversation_id?: string | null;
  message_at?: string;
  estimated_at?: string;
  upstream_model?: string;
  stage?: string;
  model_version?: string;
  score?: number;
  predicted_rating?: number;
  predicted_value?: string | null;
  confidence?: number;
  explicit_rating?: number | null;
  label?: number | null;
  top_factors?: Record<string, number>;
  signals?: Record<string, number>;
}

export type Metrics = Record<string, number | string | null>;

export interface ModelVersion {
  id?: string;
  kind?: string;
  inserted_at?: string;
  promoted?: boolean;
  gate?: string | null;
  metrics?: Metrics;
  compared_metrics?: Metrics;
  history?: Metrics[];
}

export interface PromptLabel {
  env_id?: string;
  label?: string;
  version?: number | null;
  version_id?: string;
  previous_version_id?: string | null;
  updated_at?: string;
}

export type PromptType = "managed" | "basic";

export interface Prompt {
  id: string;
  slug: string;
  /** managed: messages, variables and a model; basic: a text included in system prompts */
  type?: PromptType;
  description?: string | null;
  latest_version?: number;
  labels?: PromptLabel[];
  inserted_at?: string;
  updated_at?: string;
  /** what a type change did (ai_prompts.update) */
  warnings?: string[];
}

export interface TemplateMessage {
  role: string;
  content: string;
}

export interface PromptVersion {
  id: string;
  number: number;
  model?: string | null;
  /** a basic version's text */
  content?: string | null;
  template?: TemplateMessage[];
  variables_schema?: Record<string, unknown>;
  params?: Record<string, unknown>;
  cache_breakpoints?: number[];
  warnings?: string[];
  created_by?: string;
  inserted_at?: string;
}

export interface PlaygroundResult {
  /** position in the run's targets */
  index?: number;
  model?: string;
  /** the call's row in the AI request log */
  request_id?: string | null;
  /** time to the first token (streamed runs) */
  ttft_ms?: number | null;
  ok?: boolean;
  text?: string | null;
  error?: { code?: string; message?: string } | null;
  status?: number | null;
  latency_ms?: number | null;
  cost_micros?: number | null;
  finish_reason?: string | null;
  upstream_model?: string | null;
  provider_id?: string | null;
  usage?: Record<string, number>;
}

export interface Dataset {
  id: string;
  slug: string;
  name?: string;
  description?: string | null;
  item_count?: number;
  updated_at?: string;
  /** where the items came from (Hugging Face, a preprocess) */
  origin?: DatasetOrigin | null;
  /** the last job writing into it (a Hugging Face import, a preprocess) */
  job?: DatasetJob | null;
}

export interface DatasetItem {
  id: string;
  input?: { messages?: TemplateMessage[]; variables?: Record<string, unknown> | null };
  expected?: string | null;
  metadata?: Record<string, unknown>;
  source?: string;
  inserted_at?: string;
}

export const EVALUATOR_KINDS = [
  "exact",
  "contains",
  "regex",
  "json_schema",
  "llm_judge",
  "script",
] as const;
export type EvaluatorKind = (typeof EVALUATOR_KINDS)[number];

export interface Evaluator {
  id: string;
  slug: string;
  name?: string;
  kind?: EvaluatorKind;
  config?: Record<string, unknown>;
  updated_at?: string;
}

export interface SummaryCell {
  count?: number;
  scored?: number;
  passed?: number;
  mean?: number | null;
}

export interface EvalRun {
  id: string;
  name?: string | null;
  status?: string;
  dataset_id?: string;
  evaluator_ids?: string[];
  subjects?: { model?: string; prompt?: string; label?: string; version?: number }[];
  items_done?: number;
  items_total?: number;
  cost_micros?: number;
  cost_cap_micros?: number;
  error?: string | null;
  summary?: Record<string, Record<string, SummaryCell>>;
  inserted_at?: string;
  started_at?: string | null;
  finished_at?: string | null;
}

export interface EvalResult {
  item_id?: string | null;
  subject?: string;
  subject_index?: number;
  evaluator_id?: string;
  evaluator_kind?: string;
  score?: number | null;
  passed?: boolean | null;
  reason?: string;
  output?: string;
  error?: string | null;
  latency_ms?: number;
  subject_cost_micros?: number;
  eval_cost_micros?: number;
  ts?: string;
}

export interface OnlineEval {
  id: string;
  name?: string;
  enabled?: boolean;
  sample_rate?: number;
  models?: string[];
  evaluator_ids?: string[];
  updated_at?: string;
}

export interface AiFile {
  id: string;
  filename?: string;
  purpose?: string;
  bytes?: number;
  status?: string;
  status_details?: string | null;
  created_at?: number;
  expires_at?: number | null;
}

export interface Batch {
  id: string;
  status?: string;
  endpoint?: string;
  model?: string;
  input_file_id?: string;
  output_file_id?: string | null;
  error_file_id?: string | null;
  request_counts?: { total?: number; completed?: number; failed?: number };
  created_at?: number;
  completed_at?: number | null;
  expires_at?: number;
  ket?: {
    cost_micros?: number | null;
    est_cost_micros?: number;
    mode?: string;
    upstream_model?: string;
  };
  metadata?: Record<string, unknown>;
}

export interface VideoJob {
  id: string;
  status?: string;
  kind?: string;
  model?: string | null;
  upstream_model?: string;
  key_id?: string;
  key_kind?: string;
  progress?: number | null;
  cost_micros?: number | null;
  est_cost_micros?: number;
  error?: { code?: string; message?: string } | null;
  params?: Record<string, unknown>;
  outputs?: {
    index?: number;
    mime?: string | null;
    bytes?: number | null;
    stored?: boolean;
    not_stored?: string | null;
  }[];
  inserted_at?: string;
  completed_at?: string | null;
  expires_at?: string;
}

export interface StatusTarget {
  upstream_model?: string;
  state?: string;
  status?: number;
  factor?: number;
  uptime_last_30m?: number | null;
  uptime_last_30d?: number | null;
  requests_last_30d?: number;
  incidents?: { kind?: string; started_at?: string; duration_ms?: number }[];
}

export interface StatusProvider {
  provider_id?: string;
  slug?: string;
  api_type?: string;
  status?: string;
  usable?: boolean;
  unusable_reason?: string | null;
  targets?: StatusTarget[];
}

export interface Endpoint {
  name?: string;
  provider_name?: string;
  tag?: string;
  context_length?: number | null;
  pricing?: Record<string, string | null>;
  status?: number;
  uptime_last_30m?: number | null;
  latency_last_30m?: number | null;
  throughput_last_30m?: number | null;
  ket?: {
    upstream_model?: string;
    weight?: number;
    priority?: number;
    last_30d?: { requests?: number; errors?: number; uptime?: number | null; ttft_ms?: number };
    uptime_buckets?: { start: string; requests: number; errors: number }[] | null;
  };
}

// --- formats ---------------------------------------------------------------------------------------------------

const usd = new Intl.NumberFormat(locale, { style: "currency", currency: "USD" });
const usd4 = new Intl.NumberFormat(locale, {
  style: "currency",
  currency: "USD",
  minimumFractionDigits: 4,
  maximumFractionDigits: 4,
});

/** USD micros: cents from a dollar up, four decimals below (AI calls often cost $0.0004), so columns line up. */
export function fmtCost(micros: number | null | undefined): string {
  if (micros == null) return "–";
  const v = micros / 1e6;
  return v !== 0 && Math.abs(v) < 1 ? usd4.format(v) : usd.format(v);
}

/** The exact USD amount of micros (hover titles). */
export const fmtCostExact = (micros: number | null | undefined) =>
  micros == null ? "–" : `$${(micros / 1e6).toFixed(6)}`;

const plain = new Intl.NumberFormat(locale);
/** Milliseconds as `840 ms`, `2.4 s` or `3 min`. */
export function fmtMs(ms: number | null | undefined): string {
  if (ms == null) return "–";
  if (ms < 1000) return `${plain.format(Math.round(ms))} ms`;
  return ms < 60_000
    ? `${(ms / 1000).toFixed(1)} s`
    : `${plain.format(Math.round(ms / 60_000))} min`;
}

const bytesFmt = new Intl.NumberFormat(locale, { maximumFractionDigits: 1 });
export function fmtBytes(n: number | null | undefined): string {
  if (n == null) return "–";
  const units = ["B", "KB", "MB", "GB", "TB", "PB"];
  let v = n;
  let u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return `${bytesFmt.format(v)} ${units[u]}`;
}

/** Unix seconds (OpenAI-shaped file and batch objects) as ISO. */
export const unixIso = (s: number | null | undefined) =>
  s == null ? undefined : new Date(s * 1000).toISOString();

/** Input + output tokens of a request (reasoning is part of output; cache reads are part of input). */
export const tokensOf = (u: Usage | undefined) => (u?.input ?? 0) + (u?.output ?? 0);

/** The request's status for the badge (ok | error | upstream_error | client_aborted), from the HTTP status if absent. */
export const requestStatus = (r: AiRequest): string =>
  r.status ?? ((r.http_status ?? 200) < 400 ? "ok" : "error");

export const REQUEST_STATUSES = ["ok", "error", "upstream_error", "client_aborted"] as const;

// --- spend -----------------------------------------------------------------------------------------------------

/**
 * Spend rows grouped by `group` → stacked chart columns: the `top` groups by total of `value`, the rest summed as
 * "other" (DESIGN.md: at most 6 series). Rows without a window are skipped; missing buckets are 0.
 */
export function groupColumns(
  rows: SpendRow[],
  value: (r: SpendRow) => number,
  top = 5,
  labels: { other: string; none: string } = { other: "Other", none: "(none)" },
): Columns {
  const totals = new Map<string, number>();
  for (const r of rows) {
    const g = r.group ?? labels.none;
    totals.set(g, (totals.get(g) ?? 0) + value(r));
  }
  const ranked = [...totals.entries()].sort((a, b) => b[1] - a[1]).map(([g]) => g);
  const keep = ranked.slice(0, top);
  const hasOther = ranked.length > top;
  const series = hasOther ? [...keep, labels.other] : keep;
  const xs = [
    ...new Set(
      rows
        .filter((r) => r.window_start)
        .map((r) => Math.floor(new Date(r.window_start as string).getTime() / 1000)),
    ),
  ].sort((a, b) => a - b);
  const at = new Map(xs.map((x, i) => [x, i]));
  const ys = series.map(() => new Array<number>(xs.length).fill(0));
  for (const r of rows) {
    if (!r.window_start) continue;
    const i = at.get(Math.floor(new Date(r.window_start).getTime() / 1000));
    if (i === undefined) continue;
    const g = r.group ?? labels.none;
    const s = keep.includes(g) ? keep.indexOf(g) : series.length - 1;
    ys[s][i] += value(r);
  }
  return { xs, ys, labels: series };
}

/** Totals per group, highest cost first. */
export function groupTotals(rows: SpendRow[], none = "(none)") {
  const m = new Map<string, { group: string; cost: number; requests: number; tokens: number }>();
  for (const r of rows) {
    const g = r.group ?? none;
    const cur = m.get(g) ?? { group: g, cost: 0, requests: 0, tokens: 0 };
    cur.cost += r.cost_micros ?? 0;
    cur.requests += r.requests ?? 0;
    cur.tokens += r.tokens ?? 0;
    m.set(g, cur);
  }
  return [...m.values()].sort((a, b) => b.cost - a.cost || b.requests - a.requests);
}

// --- satisfaction ----------------------------------------------------------------------------------------------

/** Message-weighted means of a summary's groups (the "none" grouping has one group already). */
export function satTotals(groups: SatGroup[]) {
  const n = groups.reduce((a, g) => a + (g.messages ?? 0), 0);
  const w = (f: (g: SatGroup) => number | null | undefined) => {
    let num = 0;
    let den = 0;
    for (const g of groups) {
      const v = f(g);
      if (v == null) continue;
      num += v * (g.messages ?? 0);
      den += g.messages ?? 0;
    }
    return den ? num / den : null;
  };
  const ratings = [0, 0, 0, 0, 0];
  for (const g of groups)
    (g.predicted_ratings ?? []).forEach((c, i) => {
      ratings[i] += c ?? 0;
    });
  return {
    messages: n,
    labelled: groups.reduce((a, g) => a + (g.labelled ?? 0), 0),
    meanScore: w((g) => g.mean_score),
    meanLabel: w((g) => g.mean_label),
    coverage: w((g) => g.coverage),
    copy: w((g) => g.copy_rate),
    regenerate: w((g) => g.regenerate_rate),
    abandon: w((g) => g.abandon_rate),
    ratings,
  };
}

// --- evals -----------------------------------------------------------------------------------------------------

/** A subject's display name: the model, or `prompt@label` (with the model override after a slash). */
export function subjectName(s: NonNullable<EvalRun["subjects"]>[number] | undefined) {
  if (!s) return "?";
  if (s.prompt) {
    const at = s.label ?? (s.version != null ? `v${s.version}` : "");
    return `${s.prompt}${at ? `@${at}` : ""}${s.model ? ` / ${s.model}` : ""}`;
  }
  return s.model ?? "?";
}

/** The run summary as rows (one per subject) × columns (one per evaluator) of mean score and pass rate. */
export function summaryMatrix(run: EvalRun) {
  const evals = run.evaluator_ids ?? [];
  return (run.subjects ?? []).map((s, i) => ({
    subject: subjectName(s),
    index: i,
    cells: evals.map((e) => {
      const c = run.summary?.[String(i)]?.[e];
      return {
        evaluator: e,
        mean: c?.mean ?? null,
        passRate: c?.count ? (c.passed ?? 0) / c.count : null,
        count: c?.count ?? 0,
      };
    }),
  }));
}

/** The best subject per evaluator column (highest mean), for the comparison's highlight; null on ties or no data. */
export function bestPerColumn(matrix: ReturnType<typeof summaryMatrix>): (number | null)[] {
  const cols = matrix[0]?.cells.length ?? 0;
  return Array.from({ length: cols }, (_, c) => {
    let best: number | null = null;
    let bestV = Number.NEGATIVE_INFINITY;
    let tie = false;
    for (const row of matrix) {
      const v = row.cells[c].mean;
      if (v == null) continue;
      if (v > bestV) {
        bestV = v;
        best = row.index;
        tie = false;
      } else if (v === bestV) tie = true;
    }
    return matrix.length > 1 && !tie ? best : null;
  });
}

/** `{{name}}` placeholders of a template, in first-use order. */
export function templateVars(template: TemplateMessage[]): string[] {
  const out: string[] = [];
  for (const m of template)
    for (const match of m.content.matchAll(/\{\{\s*([\w.]+)\s*\}\}/g))
      if (!out.includes(match[1])) out.push(match[1]);
  return out;
}

/** Playground targets: trimmed, de-duplicated, empty ones dropped, at most 4 (ai_playground.run). */
export const cleanTargets = (ts: string[]) =>
  [...new Set(ts.map((s) => s.trim()).filter(Boolean))].slice(0, 4);

/** Uptime buckets (5 min) folded into `n` bars of uptime share (null = no traffic). */
export function foldUptime(
  buckets: { requests: number; errors: number }[] | null | undefined,
  n = 90,
): (number | null)[] {
  if (!buckets?.length) return [];
  const per = Math.ceil(buckets.length / n);
  const out: (number | null)[] = [];
  for (let i = 0; i < buckets.length; i += per) {
    const slice = buckets.slice(i, i + per);
    const req = slice.reduce((a, b) => a + b.requests, 0);
    const err = slice.reduce((a, b) => a + b.errors, 0);
    out.push(req ? (req - err) / req : null);
  }
  return out;
}

/** The placeholder that includes a basic prompt in a system message (04 §15.1). */
export const promptPlaceholder = (slug: string, label?: string) =>
  `%{ket:prompts:${slug}${label && label !== "production" ? `@${label}` : ""}}`;

/** Slugs of prompts, datasets and evaluators. */

export const SLUG = /^[a-z0-9][a-z0-9_.-]{0,63}$/;
