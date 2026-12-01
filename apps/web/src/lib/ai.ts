// AI proxy configuration (04 §18.2): the Op shapes the config pages read, and small helpers they share.

export const API_TYPES = ["openrouter", "anthropic", "google", "openai", "custom"] as const;
export type ApiType = (typeof API_TYPES)[number];

export const KINDS = [
  "chat",
  "embedding",
  "rerank",
  "image",
  "video",
  "tts",
  "stt",
  "decision",
] as const;
export type Kind = (typeof KINDS)[number];

export const CAPABILITIES = [
  "tools",
  "vision",
  "pdf",
  "audio",
  "video",
  "json_schema",
  "reasoning",
  "forced_tool_choice",
  "sampling_params",
  "mid_conversation_system",
  "budget_tokens",
  "mid_conversation_effort",
  "thinking_required",
  "supports_rerank",
] as const;

/** Model-name suffixes (04 §25.1): `model:nitro`. */
export const VARIANTS = ["nitro", "floor", "free", "online", "thinking", "extended"] as const;

export const STRATEGIES = [
  "priority_weighted",
  "lowest_cost",
  "lowest_latency",
  "balanced",
] as const;
export const RETRY_ON = [
  "rate_limited",
  "upstream_error",
  "upstream_timeout",
  "context_length_exceeded",
  "no_healthy_target",
] as const;

export interface ProviderSettings {
  api_version?: string;
  h2_ok?: boolean;
  image_route?: "images" | "chat";
  upstream_api?: "auto" | "chat" | "responses";
  max_tokens_param?: "auto" | "max_tokens" | "max_completion_tokens";
  drop_params?: string[];
  auto_correct_params?: boolean;
  save_auto_corrections?: boolean;
  no_train?: boolean;
  probe_path?: string;
  region?: string;
  stream_batch_ms?: number;
  supports_batch?: boolean;
  supports_rerank?: boolean;
  supports_responses?: boolean;
  supports_stream?: boolean;
  supports_video?: boolean;
  zdr?: boolean;
}

/** Request params of an openai provider or catalog model (04 §5.3): the output-cap field, params never sent and
 *  the reasoning_effort sent instead of the client's. */
export interface ParamShape {
  max_tokens_param?: "max_tokens" | "max_completion_tokens";
  drop_params?: string[];
  force_reasoning_effort?: string;
}

/** What the param self-heal saved for one upstream model (undo: ai_providers.undo_correction). */
export interface ParamCorrection extends ParamShape {
  at?: string;
  warning?: string;
}

export const DROPPABLE_PARAMS = [
  "temperature",
  "top_p",
  "reasoning_effort",
  "frequency_penalty",
  "presence_penalty",
  "seed",
  "parallel_tool_calls",
] as const;
export const FORCED_EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh"] as const;
/** Every reasoning effort level, lowest first (03 §7 `ReasoningEffort`). */
export const EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

export interface Provider {
  id: string;
  slug: string;
  name: string;
  api_type: ApiType;
  base_url: string;
  auth: "default" | "none";
  headers: Record<string, string>;
  settings: ProviderSettings;
  param_corrections?: Record<string, ParamCorrection>;
  owner: "org" | "project";
  org_id: string;
  project_id: string | null;
  env_id: string | null;
  script_id: string | null;
  disabled: boolean;
  disabled_in: (string | null)[] | null;
  overridden_by: string | null;
  has_key: boolean;
  key?: {
    secret_name: string;
    values: { env_id: string | null; fingerprint: string; version: number; updated_at: string }[];
  } | null;
  created_at: string;
  updated_at: string;
}

export interface ProviderPreset {
  id: string;
  name: string;
  api_type: ApiType;
  base_url: string;
  auth: "default" | "none";
  headers: Record<string, string>;
  keyless: boolean;
  note: string;
  settings: ProviderSettings;
  template?: string;
}

export interface ProviderTemplate {
  id: string;
  slug: string;
  name: string;
  note: string;
  preset: string;
  secrets: string[];
}

export interface StatusTarget {
  upstream_model: string;
  state: "closed" | "open" | "half_open";
  status: number;
  factor: number;
  requests_last_30d: number;
  uptime_last_30d: number | null;
  uptime_last_30m: number | null;
}

export interface ProviderStatus {
  provider_id: string;
  slug: string;
  api_type: string;
  status: "operational" | "degraded" | "down";
  usable: boolean;
  unusable_reason: string | null;
  targets: StatusTarget[];
}

export interface Target {
  provider_id: string;
  upstream_model: string;
  priority?: number;
  weight?: number;
  max_rpm?: number | null;
  forward_provider_prefs?: boolean;
  params_override?: Record<string, unknown>;
}

export interface Mapping {
  env_id: string;
  targets: Target[];
  strategy: (typeof STRATEGIES)[number];
  sticky: boolean;
  on_client_abort: "cancel" | "drain";
  on_client_abort_when: string | null;
  total_timeout_ms: number;
  retry: {
    max_attempts: number;
    per_attempt_timeout_ms: number;
    ttfb_timeout_ms: number;
    retry_on: (typeof RETRY_ON)[number][];
  };
  response_cache: { enabled: boolean; ttl_s: number; semantic?: Record<string, unknown> | null };
  updated_at: string | null;
}

export interface Alias {
  id: string | null;
  slug: string;
  kind: Kind;
  description: string | null;
  usage_description: string | null;
  tags: string[];
  requires: string[];
  default_params: Record<string, unknown>;
  reserved: boolean;
  mappings: Mapping[];
  updated_at: string | null;
}

export type AbortPolicy = "cancel" | "drain" | { when: string };

export interface CatalogModel {
  model: string;
  provider_id: string;
  provider_slug: string;
  upstream_model: string;
  origin: "shipped" | "sync" | "override";
  overridden: boolean;
  direct_access: boolean;
  /** explicit: a per-model choice; default: follows ai_direct_models.get_default */
  direct_access_source?: "explicit" | "default";
  on_client_abort: "cancel" | "drain" | "when" | null;
  effective_from: string | null;
  /** the efforts the model takes (its row, else the param matrix); null: not known, or thinking budgets */
  effort_levels?: string[] | null;
  /** the effort the model uses when a request sets none */
  default_effort?: string | null;
  data: {
    kind?: Kind;
    name?: string;
    context_window?: number;
    max_output?: number;
    price_input?: number;
    price_output?: number;
    price_cache_read?: number;
    price_request?: number;
    price_image?: number;
    price_search_unit?: number;
    max_documents?: number;
    tokenizer?: string;
    release_date?: string;
    capabilities?: string[];
    effort_levels?: string[];
    default_effort?: string;
    max_tokens_param?: ParamShape["max_tokens_param"];
    drop_params?: string[];
    force_reasoning_effort?: string;
    [k: string]: unknown;
  };
}

export interface PresetTemplate {
  model?: string;
  system?: string;
  params?: Record<string, unknown>;
  provider?: Record<string, unknown>;
  plugins?: Record<string, unknown>[];
  transforms?: string[];
  guardrails?: string[];
  log_level?: "none" | "metadata" | "full";
}

/** A request preset name, as the presets pages accept it. */
export const PRESET_NAME = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

export interface Preset {
  id: string;
  name: string;
  description: string | null;
  note: string | null;
  version: number;
  latest_version: number;
  template: PresetTemplate;
  labels: { env_id: string; label: string; version: number; updated_at: string }[];
  updated_at: string;
}

export interface PresetVersion {
  version: number;
  note: string | null;
  template: PresetTemplate;
  inserted_at: string;
}

export const DENY_CODES = [
  "model_not_allowed",
  "forbidden",
  "rate_limited",
  "budget_exceeded",
  "guardrail_blocked",
  "invalid_input",
] as const;

export interface RoutingRule {
  id: string;
  name: string;
  when: string;
  enabled: boolean;
  position: number;
  then: {
    route?: string;
    deny?: (typeof DENY_CODES)[number];
    message?: string;
    params?: Record<string, unknown>;
  };
  updated_at: string;
}

export const CHECK_KINDS = [
  "pii",
  "regex_deny",
  "max_input_tokens",
  "max_cost_micros",
  "json_schema",
  "moderation",
  "prompt_injection_heuristic",
] as const;
export type CheckKind = (typeof CHECK_KINDS)[number];

export interface Guardrail {
  id: string;
  name: string;
  check_kind: CheckKind;
  stage: "pre" | "post";
  action: string;
  config: Record<string, unknown>;
  applies_to: { models?: string[]; keys?: string[] };
  stream_mode: "flag" | "buffered";
  enabled: boolean;
  position: number;
  updated_at: string;
}

export const PERIODS = ["minute", "hour", "day", "week", "month", "year"] as const;
export const BUDGET_SCOPES = ["env", "key", "user", "alias", "cohort"] as const;

export interface Budget {
  id: string;
  name: string;
  scope: (typeof BUDGET_SCOPES)[number];
  scope_id: string | null;
  period: (typeof PERIODS)[number];
  limit_cost_micros: number | null;
  limit_tokens: number | null;
  mode: "soft" | "strict";
  action: string;
  alert_thresholds: number[];
  enabled: boolean;
  updated_at: string;
}

export interface BudgetStatus {
  budget: Budget;
  spent: { cost_micros: number; tokens: number; requests: number };
  used_percent: number | null;
  exceeded: boolean | null;
  window_start: string;
  window_end: string;
}

export interface RateLimit {
  id: string;
  name: string;
  scope: "env" | "key" | "user";
  scope_id: string | null;
  rpm: number | null;
  tpm: number | null;
  concurrency: number | null;
  global: boolean;
  enabled: boolean;
  updated_at: string;
}

export interface VirtualKey {
  id: string;
  name: string;
  display_prefix: string;
  allowed_aliases: string[];
  allow_raw_models: boolean;
  allowed_origins: string[];
  callback_hosts: string[];
  /** overrides the env's "Store conversations"; null inherits */
  store_conversations?: boolean | null;
  bound_user_id: string | null;
  require_user_token: boolean;
  budget_id: string | null;
  rate_limits: { rpm?: number; tpm?: number; concurrency?: number };
  expires_at: string | null;
  last_used_at: string | null;
  revoked: boolean;
  inserted_at: string;
}

export const SEARCH_KINDS = ["exa", "tavily", "brave", "serper", "searxng"] as const;

export interface SearchProvider {
  slug: string;
  kind: (typeof SEARCH_KINDS)[number];
  base_url: string;
  has_key: boolean;
  disabled: boolean;
  max_results: number | null;
  price_micros: number;
  updated_at: string | null;
}

export interface AiSettings {
  env_id: string;
  log_level: "none" | "metadata" | "full";
  body_retention_days: number;
  redact_patterns: { name: string; pattern: string }[];
  drain_max_ms: number | null;
  store_media: boolean;
  media_retention_days: number;
  media_max_bytes: number;
  files_retention_days: number | null;
  video_job_ttl_min: number;
}

/** A token count in short form: `1M`, `200K`, `512`; "—" when unknown. */
export const shortTokens = (n: number | null | undefined) =>
  n == null
    ? "—"
    : n >= 1_000_000
      ? `${+(n / 1_000_000).toFixed(2)}M`
      : n >= 1000
        ? `${Math.round(n / 1000)}K`
        : `${n}`;

/** Micro-USD (per million tokens or per unit) as a dollar amount a person types back: 3000000 → "3". */
export const microsToDollars = (micros: number | null | undefined) =>
  micros == null ? "" : String(+(micros / 1e6).toFixed(6));

/** Micro-USD per million tokens as `$3.00` (per 1M), or "—" when unknown. */
export const perMtok = (micros: number | null | undefined) =>
  micros == null ? "—" : `$${(micros / 1e6).toFixed(micros % 10_000 === 0 ? 2 : 4)}`;

/** A dollar amount typed by a person as micro-USD (`12.5` → 12 500 000); null when blank or invalid. */
export function dollarsToMicros(text: string): number | null {
  const v = Number(text.replace(/[$,\s]/g, ""));
  return text.trim() === "" || !Number.isFinite(v) || v < 0 ? null : Math.round(v * 1e6);
}

/** An optional whole number field: blank is null, anything else must be an integer ≥ 0. */
export function intOrNull(text: string): number | null | undefined {
  if (text.trim() === "") return null;
  const v = Number(text);
  return Number.isInteger(v) && v >= 0 ? v : undefined;
}

/** JSON text → value, or the parse error message. */
export function parseJson(
  text: string,
): { ok: true; value: unknown } | { ok: false; error: string } {
  if (text.trim() === "") return { ok: true, value: {} };
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch (e) {
    return { ok: false, error: (e as Error).message };
  }
}

export const pretty = (v: unknown) =>
  v == null || (typeof v === "object" && Object.keys(v).length === 0)
    ? ""
    : JSON.stringify(v, null, 2);

/** `model:variant` split; an empty variant is none. */
export function splitVariant(model: string): [string, string] {
  const i = model.lastIndexOf(":");
  const v = i > 0 ? model.slice(i + 1) : "";
  return (VARIANTS as readonly string[]).includes(v) ? [model.slice(0, i), v] : [model, ""];
}

/** The `line:col` of an invalid KEX expression from an Op error's details (`ai_routing_rules.*`, abort `when`). */
export function kexPosition(details: Record<string, unknown> | undefined): string | null {
  return details && typeof details.line === "number"
    ? `${details.line}:${typeof details.col === "number" ? details.col : 1}`
    : null;
}

/** Moves `list[i]` by `by` places (reorder by keyboard or drag), a new array. */
export function move<T>(list: T[], i: number, by: number): T[] {
  const j = i + by;
  if (j < 0 || j >= list.length || i === j) return list;
  const out = list.slice();
  const [x] = out.splice(i, 1);
  out.splice(j, 0, x);
  return out;
}

/** One value per line, trimmed, empty and repeated ones dropped. Unlike parseIds, commas stay (regex `{13,16}`). */
export function parseLines(text: string): string[] {
  return [
    ...new Set(
      text
        .split("\n")
        .map((l) => l.trim())
        .filter(Boolean),
    ),
  ];
}
