// Mocked Ops of the AI observability pages (OXU-344 part 2) for the screenshot harness and the Vitest page tests:
// realistic, deterministic rows (times relative to now so lists read "3 minutes ago"), typed with the page shapes.
import type { Page } from "@playwright/test";
import type {
  AiFile,
  AiRequest,
  Batch,
  Conversation,
  Dataset,
  DatasetItem,
  Endpoint,
  Estimate,
  EvalResult,
  EvalRun,
  Evaluator,
  ModelVersion,
  OnlineEval,
  Prompt,
  PromptVersion,
  SatGroup,
  SpendRow,
  StatusProvider,
  VideoJob,
} from "../src/lib/ai-obs";

type In = Record<string, unknown>;
export type AiFixture = (input: In) => unknown;

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const unixAgo = (mins: number) => Math.floor((Date.now() - mins * 60_000) / 1000);
const wave = (i: number, base: number, amp: number) =>
  Math.round(base + amp * Math.sin(i / 2.3) + (amp / 3) * Math.cos(i / 0.9));

function windows(input: In): string[] {
  const from = Date.parse(String(input.from ?? ago(7 * 1440)));
  const to = Date.parse(String(input.to ?? new Date().toISOString()));
  const step = input.period === "hour" ? 3_600_000 : 86_400_000;
  const out: string[] = [];
  for (let t = Math.ceil(from / step) * step; t < to; t += step)
    out.push(new Date(t).toISOString());
  return out;
}
const isPrevious = (input: In) =>
  Date.parse(String(input.to ?? new Date().toISOString())) < Date.now() - 30 * 60_000;

// --- requests ----------------------------------------------------------------------------------------------------

const MODELS: [requested: string, provider: string, upstream: string, kind: string][] = [
  ["support-chat", "anthropic", "claude-sonnet-4-5", "chat"],
  ["gpt-4.1-mini", "openai", "gpt-4.1-mini", "chat"],
  ["summarize", "openrouter", "google/gemini-2.5-flash", "chat"],
  ["embed-docs", "openai", "text-embedding-3-small", "embedding"],
  ["support-chat", "openai", "gpt-4.1", "chat"],
  ["ket.decide", "anthropic", "claude-haiku-4-5", "decision"],
];
const STATUSES = [
  "ok",
  "ok",
  "ok",
  "ok",
  "ok",
  "upstream_error",
  "ok",
  "client_aborted",
  "ok",
  "error",
];

export function request(i: number, extra: Partial<AiRequest> = {}): AiRequest {
  const [requested, provider, upstream, kind] = MODELS[i % MODELS.length];
  const status = STATUSES[i % STATUSES.length];
  const input = kind === "embedding" ? 812 : wave(i, 2400, 1600);
  const output =
    kind === "embedding" ? 0 : status === "client_aborted" ? 37 : wave(i + 3, 420, 300);
  return {
    id: `air_01jd${String(4000 + i).padStart(6, "0")}`,
    ts: ago(i * 3 + 1),
    status,
    http_status:
      status === "ok" || status === "client_aborted" ? 200 : status === "error" ? 429 : 502,
    error_code:
      status === "upstream_error"
        ? "upstream_unavailable"
        : status === "error"
          ? "budget_exceeded"
          : null,
    requested_model: requested,
    upstream_model: upstream,
    alias: requested.includes("-chat") || requested === "summarize" ? requested : null,
    provider_id: `prv_${provider}`,
    provider_slug: provider,
    api_type: provider === "anthropic" ? "anthropic" : "openai",
    model_kind: kind,
    ingress_format: "oai_chat",
    egress_format: provider === "anthropic" ? "an_msg" : "oai_chat",
    stream: kind === "chat",
    usage: {
      input,
      output,
      cache_read: i % 3 === 0 ? Math.round(input * 0.6) : 0,
      reasoning: i % 4 === 1 ? 128 : 0,
    },
    usage_estimated: status === "client_aborted",
    cost_micros: status === "error" ? 0 : Math.round(input * 2.4 + output * 11),
    provider_cost_micros: status === "error" ? 0 : Math.round(input * 2.4 + output * 11),
    upstream_cost_micros:
      provider === "openrouter" ? Math.round(input * 2.5 + output * 10.6) : null,
    latency_ms: kind === "embedding" ? 142 : wave(i, 2100, 1300),
    ttft_ms: kind === "embedding" ? undefined : wave(i + 1, 520, 260),
    ket_overhead_us: wave(i, 2400, 900),
    attempts: status === "upstream_error" ? 3 : i % 5 === 4 ? 2 : 1,
    route_reason: i % 5 === 4 ? "fallback" : "primary",
    abort_action: status === "client_aborted" ? "drain" : null,
    finish_reason: status === "ok" ? (kind === "chat" ? "stop" : null) : null,
    key_id: i % 2 ? "key_ios_app" : "vk_support_widget",
    key_kind: i % 2 ? "app" : "virtual",
    user_id: `usr_${(i % 7) + 1}`,
    app_user_id: `u_${1000 + (i % 7)}`,
    app: i % 3 === 0 ? "Support widget" : i % 3 === 1 ? "iOS app" : null,
    client: "ket-js/1.4.0",
    conversation_id: i % 2 === 0 ? `cnv_${(i % 6) + 1}` : null,
    message_id: i % 2 === 0 ? `msg_${i}` : null,
    trace_id: `4bf92f3577b34da6a3ce929d0e0e${String(i).padStart(4, "0")}`,
    log_level: i % 3 === 0 ? "full" : "metadata",
    log_level_source: "env",
    has_body: i % 3 === 0,
    properties: i % 3 === 0 ? { plan: "pro", locale: "it-IT" } : {},
    insured: false,
    ...extra,
  };
}

export const REQUESTS = Array.from({ length: 24 }, (_, i) => request(i));

const BODY = {
  masked: false,
  redactions: { email: 1, card: 0 },
  response_kind: "sse",
  request: {
    model: "support-chat",
    stream: true,
    messages: [
      { role: "system", content: "You are Acme's support assistant. Be brief and friendly." },
      {
        role: "user",
        content: "My invoice for October shows two charges. Email me at [REDACTED:email].",
      },
    ],
  },
  response: [
    { event: "message_start", data: { id: "msg_01", model: "claude-sonnet-4-5" } },
    {
      event: "content_block_delta",
      data: { delta: { text: "Sorry about that! I see two charges…" } },
    },
    { event: "message_stop", data: {} },
  ],
};

// --- spend -------------------------------------------------------------------------------------------------------

const SPEND_GROUPS: Record<string, string[]> = {
  alias: ["support-chat", "summarize", "embed-docs", "ket.decide"],
  model: [
    "claude-sonnet-4-5",
    "gpt-4.1-mini",
    "google/gemini-2.5-flash",
    "gpt-4.1",
    "text-embedding-3-small",
    "claude-haiku-4-5",
    "mistral-large",
  ],
  provider: ["anthropic", "openai", "openrouter"],
  key: ["vk_support_widget", "key_ios_app", "key_backend"],
  user: ["usr_1", "usr_2", "usr_3"],
  app: ["Support widget", "iOS app", "Internal tools"],
};

function spendQuery(input: In) {
  const prev = isPrevious(input);
  const groups = input.group_by ? (SPEND_GROUPS[String(input.group_by)] ?? [null]) : [null];
  const rows: SpendRow[] = [];
  windows(input).forEach((window_start, i) => {
    groups.forEach((group, g) => {
      const share = 1 / (g + 1.4);
      rows.push({
        window_start,
        group,
        requests: Math.round(wave(i + g, prev ? 820 : 760, 180) * share),
        tokens: Math.round(wave(i + g, 410_000, 90_000) * share),
        cost_micros: Math.round(wave(i + g, prev ? 3_900_000 : 4_600_000, 900_000) * share),
      });
    });
  });
  return { period: input.period, timezone: "Europe/Rome", rows };
}

// --- conversations -----------------------------------------------------------------------------------------------

export const conversation = (n: number, extra: Partial<Conversation> = {}): Conversation => ({
  id: `cnv_${n}`,
  external_id:
    n === 3
      ? "thread_9f2c-very-long-external-identifier-from-the-mobile-client-0042"
      : `thr_${4100 + n}`,
  user_id: `usr_${n}`,
  first_seen_at: ago(n * 190 + 60),
  last_seen_at: ago(n * 17),
  ended_at: n > 4 ? ago(n * 15) : null,
  turns: wave(n, 9, 6),
  messages: wave(n, 18, 12),
  model_override: n === 1 ? "gpt-4.1" : null,
  effort_override: n === 1 ? "high" : null,
  params_override: {},
  metadata: { channel: n % 2 ? "web" : "ios" },
  usage: {
    input_tokens: wave(n, 24_000, 9000),
    output_tokens: wave(n, 4200, 1500),
    cache_read_tokens: wave(n, 14_000, 5000),
    cache_write_tokens: 2048,
    tokens: wave(n, 28_000, 10_000),
    cost_micros: wave(n, 182_000, 90_000),
  },
  stored: true,
  identified_by: (["explicit", "history", "cache_key"] as const)[n % 3],
  provider_id: n % 2 ? "prv_ant" : "prv_oai",
  provider: n % 2 ? "anthropic" : "openai",
  upstream_model: n % 2 ? "claude-sonnet-4-5" : "gpt-4.1-mini",
  key_id: "key_01jbk",
  alias_id: "mdl_support",
  cache_hits: Math.max(wave(n, 9, 6) - (n % 3), 0),
  cache_savings_micros: null,
  ...extra,
});

/** A conversation rebuilt from the request log ("Store conversations" off). */
export const derivedConversation = (n: number): Conversation =>
  conversation(n, {
    external_id: null,
    stored: false,
    ended_at: null,
    messages: null,
    model_override: null,
    effort_override: null,
    metadata: {},
    cache_savings_micros: wave(n, 41_000, 20_000),
  });

/** ai_spend.cache rows per group. */
export function spendCache(input: In) {
  // the spend groups' first three, so the breakdown joins them (embeddings never read a prompt cache)
  return {
    group_by: input.group_by ?? "provider",
    rows: (SPEND_GROUPS[String(input.group_by ?? "provider")] ?? []).slice(0, 3).map((g, k) => ({
      group: g,
      requests: 1200 - k * 400,
      cache_hits: [930, 310, 12][k],
      input_tokens: 410_000 - k * 90_000,
      cache_read_tokens: [2_900_000, 640_000, 9000][k],
      cache_write_tokens: 120_000,
      savings_micros: [6_525_000, 1_420_000, 18_000][k],
      cost_micros: 3_100_000 - k * 900_000,
    })),
  };
}

const ESTIMATES: Estimate[] = [0, 2, 4, 6].map((i, k) => ({
  message_id: `msg_${i}`,
  conversation_id: "cnv_1",
  message_at: ago(i * 3 + 1),
  estimated_at: ago(i * 3),
  upstream_model: "claude-sonnet-4-5",
  stage: k === 2 ? "judge" : "estimator",
  model_version: "sat_v7",
  score: [0.82, 0.64, 0.31, 0.77][k],
  predicted_rating: [5, 4, 2, 4][k],
  predicted_value: null,
  confidence: [0.91, 0.72, 0.58, 0.84][k],
  explicit_rating: k === 2 ? 1 : null,
  label: null,
  top_factors: { regenerated: k === 2 ? -0.4 : 0, copied: k === 0 ? 0.3 : 0, latency_ms: -0.05 },
  signals: { copied: k === 0 ? 1 : 0, regenerated: k === 2 ? 1 : 0 },
}));

// --- satisfaction ------------------------------------------------------------------------------------------------

const satGroup = (key: string | null, i: number, extra: Partial<SatGroup> = {}): SatGroup => ({
  key,
  messages: wave(i, 1800, 700),
  mean_score: 0.71 + 0.06 * Math.sin(i / 1.7),
  labelled: wave(i, 140, 60),
  mean_label: 0.74 + 0.05 * Math.cos(i),
  predicted_ratings: [
    wave(i, 60, 20),
    wave(i, 110, 30),
    wave(i, 260, 50),
    wave(i, 620, 120),
    wave(i, 760, 140),
  ],
  copy_rate: 0.22 + 0.04 * Math.sin(i),
  regenerate_rate: 0.07 + 0.02 * Math.cos(i),
  abandon_rate: 0.11 + 0.03 * Math.sin(i / 2),
  coverage: 0.93,
  ...extra,
});

const SAT_BY: Record<string, string[]> = {
  model: ["claude-sonnet-4-5", "gpt-4.1-mini", "google/gemini-2.5-flash", "gpt-4.1"],
  alias: ["support-chat", "summarize"],
  provider: ["anthropic", "openai", "openrouter"],
  client: ["ket-js/1.4.0", "ket-swift/0.9.2"],
  cohort: ["Paying customers", "Trial users"],
};

function satSummary(input: In) {
  const by = String(input.group_by ?? "none");
  let groups: SatGroup[];
  if (by === "none") groups = [satGroup(null, isPrevious(input) ? 3 : 0)];
  else if (by === "day")
    groups = windows({ ...input, period: "day" }).map((d, i) => satGroup(d.slice(0, 10), i));
  else groups = (SAT_BY[by] ?? ["(none)"]).map((k, i) => satGroup(k, i + 1));
  return {
    from: input.from,
    to: input.to,
    groups,
    worst_conversations: [3, 5, 1, 4].map((n, i) => ({
      conversation_id: `cnv_${n}`,
      mean_score: [0.18, 0.24, 0.31, 0.39][i],
      messages: [14, 9, 22, 6][i],
    })),
  };
}

const VERSIONS: ModelVersion[] = [7, 6, 5].map((n, i) => ({
  id: `sat_v${n}`,
  kind: "logistic",
  inserted_at: ago(i * 7 * 1440 + 300),
  promoted: i !== 1,
  gate: i === 1 ? "auc_regressed" : null,
  metrics: {
    auc: [0.81, 0.77, 0.79][i],
    ece: [0.031, 0.044, 0.038][i],
    brier: [0.152, 0.171, 0.163][i],
    spearman: [0.52, 0.47, 0.49][i],
    coverage: [0.93, 0.9, 0.91][i],
    n: [4210, 3880, 3302][i],
  },
  compared_metrics:
    i === 0
      ? { auc: 0.79, ece: 0.038, brier: 0.163, spearman: 0.49, coverage: 0.91, n: 3302 }
      : ({} as Record<string, number>),
  history:
    i === 0
      ? Array.from({ length: 10 }, (_, d) => ({
          at: ago((9 - d) * 1440),
          auc: 0.76 + d * 0.006,
          coverage: 0.86 + d * 0.007,
          n: 300 + d * 40,
        }))
      : [],
}));

// --- prompts -----------------------------------------------------------------------------------------------------

const PROMPTS: Prompt[] = [
  ["support-reply", "Replies to support tickets in the brand voice", 12],
  ["summarize-thread", "Summarizes a conversation for the agent handoff", 4],
  ["classify-intent", null, 7],
  ["onboarding-welcome-email-personalized-for-enterprise-trials", "Welcome email draft", 2],
].map(([slug, description, n], i) => ({
  id: `prm_${i + 1}`,
  slug: slug as string,
  description: description as string | null,
  latest_version: n as number,
  labels: [
    {
      env_id: "env_production",
      label: "production",
      version: (n as number) - 1,
      version_id: `pv_${i}_p`,
    },
    { env_id: "env_staging", label: "staging", version: n as number, version_id: `pv_${i}_s` },
  ],
  inserted_at: ago(40 * 1440 + i * 600),
  updated_at: ago(i * 300 + 45),
}));

const BRAND_TONE =
  "Write like Acme's support team: warm, brief and specific.\n\n- Lead with the answer, then the steps.\n- Never promise refunds or dates; link to the help center instead.\n- No emoji, no exclamation marks.";

// a basic prompt (04 §15.1): a text that system prompts include as %{ket:prompts:brand-tone}
PROMPTS.push({
  id: "prm_5",
  slug: "brand-tone",
  type: "basic",
  description: "House voice for every assistant",
  latest_version: 3,
  labels: [
    { env_id: "env_production", label: "production", version: 3, version_id: "pvb_3" },
    { env_id: "env_staging", label: "staging", version: 3, version_id: "pvb_3" },
  ],
  inserted_at: ago(9 * 1440),
  updated_at: ago(180),
});
for (const p of PROMPTS) p.type ??= "managed";

const basicVersion = (number: number): PromptVersion => ({
  id: `pvb_${number}`,
  number,
  model: null,
  content: number === 3 ? BRAND_TONE : BRAND_TONE.split("\n")[0],
  template: [{ role: "system", content: BRAND_TONE }],
  variables_schema: {},
  params: {},
  cache_breakpoints: [],
  warnings: [],
  inserted_at: ago((4 - number) * 1440),
});

const promptVersion = (number: number): PromptVersion => ({
  id: `pv_${number}`,
  number,
  model: number > 10 ? "support-chat" : "gpt-4.1-mini",
  template: [
    {
      role: "system",
      content:
        "You are Acme's support assistant. Answer in {{language}}. Keep replies under 120 words and link to the help center when useful.",
    },
    {
      role: "user",
      content: "Customer {{customer_name}} on the {{plan}} plan writes:\n\n{{message}}",
    },
  ],
  variables_schema: {
    type: "object",
    properties: {
      language: { type: "string" },
      customer_name: { type: "string" },
      plan: { type: "string", enum: ["free", "pro", "enterprise"] },
      message: { type: "string" },
    },
    required: ["message"],
  },
  params: { temperature: 0.3, max_tokens: 600 },
  cache_breakpoints: [0],
  warnings: number === 12 ? ["variable language sits inside the cached prefix (message 0)"] : [],
  created_by: "ada@example.com",
  inserted_at: ago((12 - number) * 1440 + 120),
});

// --- evals -------------------------------------------------------------------------------------------------------

const DATASETS: Dataset[] = [
  ["support-golden", "Support golden set", "Hand-picked tickets with approved answers", 120],
  ["refund-edge-cases", "Refund edge cases", null, 38],
  ["intent-labels", "Intent labels", "Production samples labelled by the CX team", 1840],
].map(([slug, name, description, item_count], i) => ({
  id: `eds_${i + 1}`,
  slug: slug as string,
  name: name as string,
  description: description as string | null,
  item_count: item_count as number,
  updated_at: ago(i * 1440 + 90),
}));
// the golden set came from Hugging Face; a preprocess copy of it is filling up (owner item 3g)
DATASETS[0].origin = {
  kind: "huggingface",
  dataset: "acme-cx/support-tickets",
  config: "default",
  split: "test",
  public: true,
  url: "https://huggingface.co/datasets/acme-cx/support-tickets",
};
DATASETS.push({
  id: "eds_4",
  slug: "support-golden-v2",
  name: "Support golden set (preprocessed)",
  description: null,
  item_count: 64,
  updated_at: ago(1),
  origin: {
    kind: "preprocess",
    from: "eds_1",
    from_slug: "support-golden",
    script: "clean-tickets",
  },
  job: { kind: "preprocess", status: "running", total: 120, done: 72, added: 64, skipped: 8 },
});

const HF_PREVIEW = {
  hf_dataset: "openai/gsm8k",
  splits: [
    { config: "main", split: "train" },
    { config: "main", split: "test" },
    { config: "socratic", split: "test" },
  ],
  config: "main",
  split: "test",
  features: [
    { name: "question", type: "string" },
    { name: "answer", type: "string" },
    { name: "difficulty", type: "int64" },
  ],
  rows: [
    {
      question:
        "Janet's ducks lay 16 eggs per day. She eats three for breakfast every morning and bakes muffins for her friends every day with four. How much does she make every day at the farmers' market?",
      answer:
        "Janet sells 16 - 3 - 4 = 9 duck eggs a day. She makes 9 * 2 = $18 every day. #### 18",
      difficulty: 2,
    },
  ],
  num_rows: 1319,
  mapping: {
    input: "question",
    messages: null,
    expected: "answer",
    variables: [],
    metadata: ["difficulty"],
  },
  public: true,
};

// a function: ITEMS is defined further down
const preprocessDry = () => ({
  dataset: null,
  before: ITEMS_PORTABLE(),
  after: [
    {
      id: "edi_1",
      input: "I was charged twice for October, can you refund one?",
      expected: "REFUND",
    },
    {
      id: "edi_2",
      input: "How do I export my data to CSV?",
      expected: "Settings → Data → Export, CSV format.",
    },
    {
      id: "edi_3",
      input: "Il pagamento non va a buon fine",
      expected: "Explain prepaid cards are not supported.",
    },
    {
      id: "edi_3",
      input: "con la carta prepagata",
      expected: "Explain prepaid cards are not supported.",
    },
    {
      id: "edi_5",
      input: "Can I change the billing email without losing my invoices?",
      expected: "Yes; invoices stay on the account.",
    },
  ],
});

function ITEMS_PORTABLE() {
  return ITEMS.map((i) => ({
    id: i.id,
    input: i.input?.messages?.[0]?.content as string,
    ...(i.expected ? { expected: i.expected } : {}),
  }));
}

const ITEMS: DatasetItem[] = [
  [
    "I was charged twice for October, can you refund one?",
    "Apologize, confirm the duplicate charge and start a refund.",
  ],
  ["How do I export my data to CSV?", "Settings → Data → Export, CSV format."],
  [
    "Il pagamento non va a buon fine con la carta prepagata",
    "Explain prepaid cards are not supported; offer PayPal.",
  ],
  ["cancel my account NOW", null],
  [
    "Can I change the billing email without losing my invoices?",
    "Yes; invoices stay on the account.",
  ],
].map(([q, expected], i) => ({
  id: `edi_${i + 1}`,
  input: { messages: [{ role: "user", content: q as string }], variables: null },
  expected: expected as string | null,
  metadata: i === 2 ? { language: "it" } : {},
  source: i < 3 ? "manual" : "logs",
  inserted_at: ago(i * 200 + 30),
}));

const EVALUATORS: Evaluator[] = [
  {
    id: "evl_1",
    slug: "helpful-judge",
    name: "Helpfulness (judge)",
    kind: "llm_judge",
    config: { model: "claude-sonnet-4-5", rubric: "Is the answer correct and helpful?" },
  },
  {
    id: "evl_2",
    slug: "mentions-refund",
    name: "Mentions refund",
    kind: "contains",
    config: { value: "refund", case_sensitive: false },
  },
  {
    id: "evl_3",
    slug: "json-shape",
    name: "Valid JSON reply",
    kind: "json_schema",
    config: { schema: { type: "object" } },
  },
].map((e, i) => ({ ...e, kind: e.kind as Evaluator["kind"], updated_at: ago(i * 900 + 60) }));

const RUN: EvalRun = {
  id: "evr_1",
  name: "Sonnet vs GPT-4.1 mini on golden set",
  status: "succeeded",
  dataset_id: "eds_1",
  evaluator_ids: ["evl_1", "evl_2"],
  subjects: [
    { model: "claude-sonnet-4-5" },
    { model: "gpt-4.1-mini" },
    { prompt: "support-reply", label: "production" },
  ],
  items_done: 120,
  items_total: 120,
  cost_micros: 1_842_000,
  cost_cap_micros: 5_000_000,
  error: null,
  summary: {
    "0": {
      evl_1: { count: 120, scored: 120, passed: 104, mean: 0.86 },
      evl_2: { count: 120, scored: 120, passed: 91, mean: 0.76 },
    },
    "1": {
      evl_1: { count: 120, scored: 118, passed: 88, mean: 0.74 },
      evl_2: { count: 120, scored: 120, passed: 97, mean: 0.81 },
    },
    "2": {
      evl_1: { count: 120, scored: 120, passed: 99, mean: 0.82 },
      evl_2: { count: 120, scored: 120, passed: 93, mean: 0.78 },
    },
  },
  inserted_at: ago(190),
  started_at: ago(189),
  finished_at: ago(171),
};

const RUNS: EvalRun[] = [
  {
    ...RUN,
    id: "evr_3",
    name: "Nightly regression",
    status: "running",
    items_done: 412,
    items_total: 1840,
    cost_micros: 620_000,
    dataset_id: "eds_3",
    finished_at: null,
    inserted_at: ago(14),
    started_at: ago(13),
  },
  RUN,
  {
    ...RUN,
    id: "evr_2",
    name: null,
    status: "failed",
    error: "cost cap reached ($5.00)",
    items_done: 31,
    items_total: 38,
    dataset_id: "eds_2",
    inserted_at: ago(2 * 1440),
    started_at: ago(2 * 1440),
    finished_at: ago(2 * 1440 - 6),
  },
  {
    ...RUN,
    id: "evr_0",
    name: "Refund prompt v3",
    status: "cancelled",
    items_done: 12,
    items_total: 38,
    dataset_id: "eds_2",
    inserted_at: ago(5 * 1440),
    started_at: ago(5 * 1440),
    finished_at: ago(5 * 1440 - 2),
  },
];

const RESULTS: EvalResult[] = ITEMS.flatMap((it, i) =>
  [0, 1].flatMap((s) =>
    ["evl_1", "evl_2"].map((e, k) => ({
      item_id: it.id,
      subject: s === 0 ? "claude-sonnet-4-5" : "gpt-4.1-mini",
      subject_index: s,
      evaluator_id: e,
      evaluator_kind: k ? "contains" : "llm_judge",
      score: k ? (i % 3 ? 1 : 0) : 0.6 + ((i + s) % 4) * 0.1,
      passed: k ? i % 3 !== 0 : (i + s) % 4 !== 0,
      reason: k ? "" : "Correct, polite, links to the help center.",
      output: [
        "Sorry about the double charge! I've started a refund for one of them; it shows up in 3–5 days.",
        "Go to Settings → Data → Export and pick CSV. Large projects get an email with the link.",
        "Purtroppo le carte prepagate non sono supportate: puoi usare PayPal o una carta di credito.",
        "I can help with that. Before I cancel, would you like to pause your plan instead?",
        "Yes, change it under Billing → Contact. Your past invoices stay on the account.",
      ][i],
      error: null,
      latency_ms: 1200 + i * 90,
      subject_cost_micros: 4200,
      eval_cost_micros: k ? 0 : 1800,
      ts: ago(171 + i),
    })),
  ),
);

const ONLINE: OnlineEval[] = [
  {
    id: "eon_1",
    name: "Support helpfulness",
    enabled: true,
    sample_rate: 0.05,
    models: ["support-chat"],
    evaluator_ids: ["evl_1"],
    updated_at: ago(3 * 1440),
  },
  {
    id: "eon_2",
    name: "Summaries stay JSON",
    enabled: false,
    sample_rate: 0.2,
    models: ["summarize", "gpt-4.1-mini"],
    evaluator_ids: ["evl_3"],
    updated_at: ago(9 * 1440),
  },
];

// --- files, batches, videos --------------------------------------------------------------------------------------

const FILES: AiFile[] = [
  ["batch_tickets_2026-11.jsonl", "batch", 4_812_331, "processed"],
  ["batch_output_9f2c.jsonl", "batch_output", 9_120_004, "processed"],
  ["handbook-2026.pdf", "user_data", 2_210_400, "processed"],
  ["eval_import.csv", "evals", 41_220, "uploaded"],
  ["broken.jsonl", "batch", 812, "error"],
].map(([filename, purpose, bytes, status], i) => ({
  id: `file-${(1000 + i).toString(36)}k2`,
  filename: filename as string,
  purpose: purpose as string,
  bytes: bytes as number,
  status: status as string,
  status_details: status === "error" ? "line 3: invalid JSON" : null,
  created_at: unixAgo(i * 400 + 20),
  expires_at: unixAgo(-30 * 1440),
}));

const BATCHES: Batch[] = [
  ["in_progress", 5000, 3120, 12],
  ["completed", 1200, 1194, 6],
  ["validating", 800, 0, 0],
  ["failed", 40, 0, 40],
  ["cancelled", 300, 120, 0],
].map(([status, total, completed, failed], i) => ({
  id: `batch_${(7000 + i).toString(36)}`,
  status: status as string,
  endpoint: i === 1 ? "/v1/embeddings" : "/v1/chat/completions",
  model: i === 1 ? "embed-docs" : "summarize",
  input_file_id: "file-rsk2",
  output_file_id: status === "completed" ? "file-rtk2" : null,
  error_file_id: (failed as number) > 0 ? "file-ruk2" : null,
  request_counts: {
    total: total as number,
    completed: completed as number,
    failed: failed as number,
  },
  created_at: unixAgo(i * 700 + 40),
  completed_at: status === "completed" ? unixAgo(i * 700) : null,
  expires_at: unixAgo(-1440),
  ket: {
    cost_micros: status === "completed" ? 1_204_000 : null,
    est_cost_micros: 2_400_000,
    mode: "native",
    upstream_model: "google/gemini-2.5-flash",
  },
}));

const VIDEOS: VideoJob[] = [
  ["in_progress", 42, null],
  ["completed", 100, null],
  [
    "failed",
    null,
    { code: "content_policy", message: "the prompt was rejected by the provider's safety system" },
  ],
  ["queued", 0, null],
].map(([status, progress, error], i) => ({
  id: `vid_01jd${i}x7`,
  status: status as string,
  kind: "video",
  model: "sora-2",
  upstream_model: "sora-2",
  key_id: "vk_marketing",
  key_kind: "virtual",
  progress: progress as number | null,
  cost_micros: status === "completed" ? 800_000 : null,
  est_cost_micros: 800_000,
  error: error as VideoJob["error"],
  params: {
    prompt: "A paper boat drifting down a rainy street, cinematic",
    seconds: 8,
    size: "1280x720",
  },
  outputs:
    status === "completed"
      ? [{ index: 0, mime: "video/mp4", bytes: 14_820_331, stored: true }]
      : [],
  inserted_at: ago(i * 25 + 3),
  completed_at: status === "completed" ? ago(i * 25) : null,
  expires_at: ago(-1440),
}));

// --- status ------------------------------------------------------------------------------------------------------

const STATUS: { status: string; providers: StatusProvider[] } = {
  status: "degraded",
  providers: [
    {
      provider_id: "prv_anthropic",
      slug: "anthropic",
      api_type: "anthropic",
      status: "operational",
      usable: true,
      targets: [
        {
          upstream_model: "claude-sonnet-4-5",
          state: "closed",
          status: 0,
          factor: 1,
          uptime_last_30m: 100,
          uptime_last_30d: 99.91,
          requests_last_30d: 182_331,
          incidents: [],
        },
        {
          upstream_model: "claude-haiku-4-5",
          state: "closed",
          status: 0,
          factor: 1,
          uptime_last_30m: 99.8,
          uptime_last_30d: 99.87,
          requests_last_30d: 40_120,
          incidents: [],
        },
      ],
    },
    {
      provider_id: "prv_openai",
      slug: "openai",
      api_type: "openai",
      status: "degraded",
      usable: true,
      targets: [
        {
          upstream_model: "gpt-4.1",
          state: "half_open",
          status: -2,
          factor: 0.5,
          uptime_last_30m: 91,
          uptime_last_30d: 99.62,
          requests_last_30d: 61_004,
          incidents: [
            { kind: "breaker_open", started_at: ago(42), duration_ms: 180_000 },
            { kind: "throttled", started_at: ago(3 * 1440), duration_ms: 900_000 },
          ],
        },
        {
          upstream_model: "gpt-4.1-mini",
          state: "closed",
          status: 0,
          factor: 1,
          uptime_last_30m: 100,
          uptime_last_30d: 99.95,
          requests_last_30d: 220_880,
          incidents: [],
        },
      ],
    },
    {
      provider_id: "prv_vertex",
      slug: "vertex-custom",
      api_type: "custom",
      status: "unusable",
      usable: false,
      unusable_reason: "no deployed conversion script in this environment",
      targets: [],
    },
  ],
};

const uptimeBuckets = (seed: number) =>
  Array.from({ length: 30 * 12 }, (_, i) => ({
    start: ago((360 - i) * 5),
    requests: 40 + (i % 7),
    errors: (i + seed) % 97 === 0 ? 12 : (i + seed) % 29 === 0 ? 1 : 0,
  }));

const ENDPOINTS: Endpoint[] = [
  ["Anthropic", "anthropic", "claude-sonnet-4-5", 200_000, 99.91, 612, 84, 70, 1],
  ["OpenAI", "openai", "gpt-4.1", 1_047_576, 99.62, 488, 112, 30, 2],
].map(([provider_name, tag, model, ctx, uptime, latency, tps, weight, priority], i) => ({
  name: `${provider_name} | ${model}`,
  provider_name: provider_name as string,
  tag: tag as string,
  context_length: ctx as number,
  pricing: {
    prompt: i ? "0.000002" : "0.000003",
    completion: i ? "0.000008" : "0.000015",
    input_cache_read: i ? "0.0000005" : "0.0000003",
  },
  status: i ? -2 : 0,
  uptime_last_30m: i ? 91 : 100,
  latency_last_30m: latency as number,
  throughput_last_30m: tps as number,
  ket: {
    upstream_model: model as string,
    weight: weight as number,
    priority: priority as number,
    last_30d: {
      requests: i ? 61_004 : 182_331,
      errors: i ? 232 : 164,
      uptime: uptime as number,
      ttft_ms: latency as number,
    },
    uptime_buckets: uptimeBuckets(i * 11),
  },
}));

// --- the Ops -----------------------------------------------------------------------------------------------------

const page = <K extends string>(key: K, rows: unknown[]) => ({ [key]: rows, next: null });

export const aiObsOps: Record<string, AiFixture> = {
  "ai_requests.list": (i) =>
    page(
      "requests",
      REQUESTS.filter(
        (r) =>
          (!i.status || r.status === i.status) &&
          (!i.conversation_id || r.conversation_id === i.conversation_id) &&
          (!i.requested_model || String(r.requested_model).includes(String(i.requested_model))),
      ),
    ),
  "ai_requests.get": (i) => REQUESTS.find((r) => r.id === i.request_id) ?? REQUESTS[0],
  "ai_requests.get_body": () => BODY,
  "ai_spend.current": () => ({
    timezone: "Europe/Rome",
    windows: {
      hour: { cost_micros: 412_300, requests: 96, tokens: 182_004 },
      day: { cost_micros: 6_182_000, requests: 1402, tokens: 2_910_442 },
      week: { cost_micros: 31_740_000, requests: 7710, tokens: 15_220_118 },
      month: { cost_micros: 118_402_000, requests: 29_880, tokens: 61_002_331 },
    },
  }),
  "ai_spend.query": spendQuery,
  "ai_conversations.list": (i) => ({
    ...page(
      "conversations",
      [1, 2, 3, 4, 5, 6]
        .map((n) => conversation(n))
        .filter(
          (c) =>
            (!i.user_id || c.user_id === i.user_id) &&
            (!i.provider_id || c.provider_id === i.provider_id) &&
            (!i.q || c.id === i.q || String(c.external_id ?? "").includes(String(i.q))),
        ),
    ),
    source: "stored",
  }),
  "ai_spend.cache": spendCache,
  "ai_virtual_keys.list": () =>
    page("virtual_keys", [
      { id: "key_01jbk", name: "Support widget" },
      { id: "key_01ios", name: "iOS app" },
    ]),
  "ai_conversations.get": (i) =>
    conversation(Number(String(i.conversation ?? "cnv_1").replace("cnv_", "")) || 1),
  "ai_conversations.set_override": (i) =>
    conversation(1, { model_override: String(i.model ?? "") || null }),
  "ai_conversations.clear_override": () => conversation(1),
  "ai_satisfaction.get_estimates": () => ({ estimates: ESTIMATES, next: null }),
  "ai_satisfaction.summary": satSummary,
  "ai_satisfaction.model_status": () => ({ current_version: "sat_v7", versions: VERSIONS }),
  "ai_satisfaction.get_settings": () => ({
    enabled: true,
    judge_sample: 0.02,
    confidence_threshold: 0.6,
  }),
  "ai_satisfaction.update_settings": (i) => i,
  "ai_prompts.list": () => page("prompts", PROMPTS),
  "ai_prompts.get": (i) => {
    const prompt = PROMPTS.find((p) => p.id === i.prompt || p.slug === i.prompt) ?? PROMPTS[0];
    return prompt.type === "basic"
      ? { prompt, version: basicVersion(Number(i.version ?? 3)) }
      : { prompt, version: promptVersion(Number(i.version ?? 12)) };
  },
  "ai_prompts.list_versions": (i) =>
    i.prompt === "brand-tone" || i.prompt === "prm_5"
      ? { versions: [3, 2, 1].map(basicVersion), next: null }
      : {
          versions: Array.from({ length: 12 }, (_, k) => promptVersion(12 - k)),
          next: null,
        },
  "ai_prompts.get_templating": () => ({
    project_id: "prj_app",
    env_id: "env_production",
    project: "off",
    env: null,
    effective: "off",
  }),
  "ai_prompts.render": () => ({ model: "support-chat", messages: promptVersion(12).template }),
  "ai_eval_runs.list": () => page("runs", RUNS),
  "ai_eval_runs.get": (i) => RUNS.find((r) => r.id === i.id) ?? RUN,
  "ai_eval_runs.cancel": () => ({ ...RUNS[0], status: "cancelling" }),
  "ai_eval_results.list": (i) =>
    page(
      "results",
      i.online_eval_id ? RESULTS.map((r, k) => ({ ...r, ts: ago(k * 600) })) : RESULTS,
    ),
  "ai_eval_datasets.list": () => page("datasets", DATASETS),
  "ai_eval_datasets.get": (i) =>
    DATASETS.find((d) => d.id === i.dataset || d.slug === i.dataset) ?? DATASETS[0],
  "ai_eval_datasets.list_items": () => page("items", ITEMS),
  "ai_eval_datasets.hf_preview": () => HF_PREVIEW,
  "ai_eval_datasets.hf_import": (i) => ({
    ...DATASETS[0],
    job: { kind: "hf_import", status: "queued", total: i.limit ?? 1000, done: 0 },
  }),
  "ai_eval_datasets.preprocess": (i) =>
    i.dry_run ? preprocessDry() : { dataset: DATASETS[3], before: [], after: [] },
  "ai_eval_datasets.export": (i) => ({
    format: i.format,
    url: `https://ket.example.com/api/v1/objects/${String(i.format)}-token`,
    expires_at: ago(-60),
    items: 120,
    files:
      i.format === "huggingface"
        ? [
            {
              url: "https://huggingface.co/datasets/acme-cx/support-tickets/resolve/refs%2Fconvert%2Fparquet/default/test/0000.parquet",
              size: 41_908,
            },
          ]
        : null,
  }),
  "script_handlers.list": () => ({
    version: 3,
    hooks: [
      {
        hook: "dataset.preprocess",
        family: "ai",
        variant: "sync",
        handlers: [{ script: "clean-tickets" }, { script: "split-multilingual" }],
      },
    ],
  }),
  "secrets.list": () => ({
    secrets: [{ name: "HF_TOKEN" }, { name: "SLACK_WEBHOOK" }],
    next: null,
  }),
  "ai_evaluators.list": () => page("evaluators", EVALUATORS),
  "ai_online_evals.list": () => page("online_evals", ONLINE),
  "ai_files.list": () => ({ files: FILES, next: null }),
  "ai_batches.list": (i) =>
    page(
      "batches",
      BATCHES.filter((b) => !i.status || b.status === i.status),
    ),
  "ai_jobs.list": (i) =>
    page(
      "jobs",
      VIDEOS.filter((v) => !i.status || v.status === i.status),
    ),
  "ai_status.get": () => STATUS,
  "ai_aliases.list": () => ({
    aliases: [
      { id: "mdl_support", slug: "support-chat" },
      { id: "mdl_summarize", slug: "summarize" },
    ],
    next: null,
  }),
  "ai_endpoints.list": (i) => ({
    data: {
      id: i.model,
      description: "Customer support chat, Sonnet first with GPT-4.1 fallback",
      endpoints: ENDPOINTS,
    },
  }),
  "ai_playground.run": (i) => ({
    run_id: "apr_1",
    results: ((i.targets as string[] | undefined) ?? ["support-chat"]).map((model, k) =>
      model.includes("broken")
        ? {
            index: k,
            model,
            ok: false,
            status: 400,
            text: null,
            latency_ms: 310,
            ttft_ms: null,
            request_id: `air_play_${k}`,
            error: {
              code: "upstream_error",
              message: "The provider answered 400: max_tokens is larger than this model allows",
            },
          }
        : {
            index: k,
            model,
            ok: true,
            text: ANSWERS[k % ANSWERS.length],
            status: 200,
            latency_ms: 900 + k * 400,
            ttft_ms: 240 + k * 90,
            request_id: `air_play_${k}`,
            cost_micros: 3100 + k * 900,
            finish_reason: "stop",
            upstream_model: model,
            usage: { input: 212, output: 41 + k * 17 },
          },
    ),
  }),
  "ai_providers.list": () => ({
    providers: [
      { id: "prv_ant", slug: "anthropic", name: "Anthropic", api_type: "anthropic" },
      { id: "prv_oai", slug: "openai", name: "OpenAI", api_type: "openai" },
    ],
    next: null,
  }),
  "ai_catalog.list": (i) => ({
    models: PLAY_CATALOG.filter(
      (m) =>
        (!i.provider_id || m.provider_id === i.provider_id) &&
        (!i.q || m.model.includes(String(i.q))),
    ),
    next: null,
  }),
  "ai_presets.list": () => ({
    presets: [
      {
        id: "rps_support",
        name: "support-bot",
        description: null,
        note: null,
        version: 3,
        latest_version: 3,
        template: {
          model: "anthropic/claude-sonnet-4-5",
          system: "You are Acme's support assistant. Be concise and friendly.",
          params: { temperature: 0.2, max_tokens: 1024, top_k: 40 },
        },
        labels: [],
        updated_at: ago(90),
      },
    ],
    next: null,
  }),
};

const ANSWERS = [
  "Sorry about the double charge! I've started a refund for one of them; it shows up on your statement in 3 to 5 business days.",
  "I see two charges of $49.00 on March 3. One is a duplicate: I've refunded it, and you'll get a confirmation email shortly.",
  "Refund started for the duplicate payment. Anything else I can help with?",
];

// `effort_levels` / `default_effort` are the effective ones ai_catalog.list serves (the row's, else the matrix's)
const playModel = (
  provider_id: string,
  provider_slug: string,
  upstream_model: string,
  data: Record<string, unknown>,
  efforts: { effort_levels?: string[] | null; default_effort?: string | null } = {},
) => ({
  model: `${provider_slug}/${upstream_model}`,
  provider_id,
  provider_slug,
  upstream_model,
  origin: "shipped",
  overridden: false,
  direct_access: true,
  on_client_abort: null,
  effective_from: null,
  effort_levels: (data.effort_levels as string[] | undefined) ?? null,
  default_effort: null,
  ...efforts,
  data: { kind: "chat", ...data },
});

const PLAY_CATALOG = [
  playModel("prv_ant", "anthropic", "claude-sonnet-4-5", {
    name: "Claude Sonnet 4.5",
    context_window: 200_000,
    max_output: 64_000,
    price_input: 3_000_000,
    price_output: 15_000_000,
    // Sonnet 4.5 takes thinking budgets, not effort levels
    capabilities: ["tools", "vision", "reasoning", "budget_tokens", "sampling_params"],
  }),
  playModel(
    "prv_ant",
    "anthropic",
    "claude-opus-5-5",
    {
      name: "Claude Opus 5.5",
      context_window: 1_000_000,
      max_output: 128_000,
      price_input: 4_000_000,
      price_output: 20_000_000,
      capabilities: ["tools", "vision", "reasoning"],
    },
    { effort_levels: ["low", "medium", "high", "xhigh", "max"], default_effort: "medium" },
  ),
  playModel("prv_oai", "openai", "gpt-5-mini", {
    name: "GPT-5 mini",
    context_window: 400_000,
    max_output: 128_000,
    price_input: 250_000,
    price_output: 2_000_000,
    capabilities: ["tools", "vision", "json_schema", "reasoning"],
    effort_levels: ["minimal", "low", "medium", "high"],
  }),
];

const R = "/acme/app/production/ai";
const empty = (key: string) => () => page(key, []);

export interface AiShot {
  name: string;
  route: string;
  ops: Record<string, AiFixture>;
  waitFor?: string;
  click?: string;
  storage?: Record<string, string>;
  sse?: Record<string, string>;
  play?: (page: Page) => Promise<void>;
}

const sse = (events: [string, unknown][]) =>
  events
    .map(
      ([e, d]) => `event: ${e}
data: ${JSON.stringify(d)}

`,
    )
    .join("");

/** Picks two models, writes a message and runs: the stream sends deltas, then the run answers. */
async function playgroundRun(page: Page, models: string[]) {
  for (const [k, m] of models.entries()) {
    if (k > 1) await page.getByRole("button", { name: "Add model" }).click();
    const input = page.getByLabel(`Model ${k + 1}`, { exact: true });
    await input.fill(m);
    await input.press("Escape");
  }
  await page
    .getByLabel("Message 1 (User)")
    .fill("I was charged twice for my March order. Can you help?");
  await page.getByRole("button", { name: /^Run/ }).click();
  await page.getByText("Request log").first().waitFor();
}

/** The screenshot manifest's AI observability routes (area `ai-obs`). */
export const AI_OBS_SHOTS: AiShot[] = [
  { name: "requests", route: `${R}/requests`, ops: aiObsOps },
  {
    name: "requests-empty",
    route: `${R}/requests`,
    ops: { ...aiObsOps, "ai_requests.list": empty("requests") },
  },
  { name: "request", route: `${R}/requests/${REQUESTS[0].id}`, ops: aiObsOps },
  { name: "request-error", route: `${R}/requests/${REQUESTS[5].id}`, ops: aiObsOps },
  { name: "spend", route: `${R}/spend/explore`, ops: aiObsOps },
  { name: "spend-total", route: `${R}/spend/explore?group=none&range=30d`, ops: aiObsOps },
  { name: "conversations", route: `${R}/conversations`, ops: aiObsOps },
  { name: "conversation", route: `${R}/conversations/cnv_1`, ops: aiObsOps },
  {
    name: "conversations-derived",
    route: `${R}/conversations?provider_id=prv_ant`,
    ops: {
      ...aiObsOps,
      "ai_conversations.list": () => ({
        conversations: [1, 3, 5].map(derivedConversation),
        next: null,
        source: "requests",
      }),
    },
  },
  {
    name: "conversation-derived",
    route: `${R}/conversations/cnv_3`,
    ops: { ...aiObsOps, "ai_conversations.get": () => derivedConversation(3) },
  },
  { name: "spend-cache", route: `${R}/spend/explore?group=provider`, ops: aiObsOps },
  { name: "satisfaction", route: `${R}/satisfaction`, ops: aiObsOps },
  { name: "satisfaction-estimator", route: `${R}/satisfaction?view=estimator`, ops: aiObsOps },
  { name: "satisfaction-settings", route: `${R}/satisfaction?view=settings`, ops: aiObsOps },
  { name: "prompts", route: `${R}/prompts`, ops: aiObsOps },
  { name: "prompt", route: `${R}/prompts/prm_1`, ops: aiObsOps },
  { name: "prompt-basic", route: `${R}/prompts/prm_5`, ops: aiObsOps },
  {
    name: "prompt-new-basic",
    route: `${R}/prompts`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "New prompt" }).click();
      await page.getByRole("button", { name: "Basic" }).click();
      await page.getByLabel("Slug").fill("brand-tone");
      await page.getByLabel("Text").fill(BRAND_TONE);
    },
  },
  {
    name: "prompt-convert",
    route: `${R}/prompts/prm_1`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "More actions" }).click();
      await page.getByRole("menuitem", { name: "Convert to basic" }).click();
      await page.getByRole("dialog").waitFor();
    },
  },
  { name: "playground", route: `${R}/playground`, ops: aiObsOps },
  {
    name: "playground-run",
    route: `${R}/playground`,
    ops: aiObsOps,
    sse: {
      "/stream": sse([
        ["ready", { run_id: "r" }],
        ["delta", { index: 0, text: "Sorry about the double charge! " }],
        ["done", { run_id: "r" }],
      ]),
    },
    play: (page) =>
      playgroundRun(page, [
        "anthropic/claude-sonnet-4-5",
        "openai/gpt-5-mini",
        "support-chat",
        "broken/model",
      ]),
  },
  {
    name: "playground-params",
    route: `${R}/playground`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByLabel("Model 1", { exact: true }).fill("anthropic/claude-sonnet-4-5");
      await page.getByLabel("Model 2", { exact: true }).fill("openai/gpt-5-mini");
      await page.getByLabel("Model 2", { exact: true }).press("Escape");
      await page.getByText("Reasoning effort").first().waitFor();
      await page.getByRole("button", { name: "Add Stop sequences" }).click();
    },
  },
  {
    name: "playground-load",
    route: `${R}/playground`,
    ops: aiObsOps,
    storage: {
      "ket:ai:recent-models:prj_app": JSON.stringify([
        "anthropic/claude-sonnet-4-5",
        "support-chat",
      ]),
    },
    play: async (page) => {
      await page.getByRole("combobox", { name: /^Load/ }).click();
      await page.getByRole("listbox").waitFor();
    },
  },
  {
    name: "playground-recent",
    route: `${R}/playground`,
    ops: aiObsOps,
    storage: {
      "ket:ai:recent-models:prj_app": JSON.stringify([
        "anthropic/claude-sonnet-4-5",
        "support-chat",
      ]),
    },
    play: async (page) => {
      await page.getByLabel("Model 1", { exact: true }).click();
      await page.getByRole("listbox").waitFor();
    },
  },
  { name: "playground-decide", route: `${R}/playground?mode=decide`, ops: aiObsOps },
  { name: "evals-runs", route: `${R}/evals`, ops: aiObsOps },
  { name: "evals-datasets", route: `${R}/evals?view=datasets`, ops: aiObsOps },
  { name: "evals-evaluators", route: `${R}/evals?view=evaluators`, ops: aiObsOps },
  { name: "evals-online", route: `${R}/evals?view=online`, ops: aiObsOps },
  { name: "evals-new-run", route: `${R}/evals`, ops: aiObsOps, click: "New run" },
  {
    name: "evals-new-dataset",
    route: `${R}/evals?view=datasets`,
    ops: aiObsOps,
    click: "New dataset",
  },
  {
    name: "evals-new-evaluator",
    route: `${R}/evals?view=evaluators`,
    ops: aiObsOps,
    click: "New evaluator",
  },
  {
    name: "evals-new-online",
    route: `${R}/evals?view=online`,
    ops: aiObsOps,
    click: "New online eval",
  },
  { name: "eval-run", route: `${R}/evals/runs/evr_1`, ops: aiObsOps },
  { name: "eval-dataset", route: `${R}/evals/datasets/eds_1`, ops: aiObsOps },
  { name: "eval-dataset-copy", route: `${R}/evals/datasets/eds_4`, ops: aiObsOps },
  {
    name: "eval-dataset-import-menu",
    route: `${R}/evals/datasets/eds_1`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Import", exact: true }).click();
      await page.getByRole("menuitem", { name: "Hugging Face" }).waitFor();
    },
  },
  {
    name: "eval-dataset-hf",
    route: `${R}/evals/datasets/eds_1`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Import", exact: true }).click();
      await page.getByRole("menuitem", { name: "Hugging Face" }).click();
      await page.getByLabel("Hugging Face dataset").fill("openai/gsm8k");
      await page.getByRole("button", { name: "Load" }).click();
      await page.getByRole("list", { name: "Columns" }).waitFor();
    },
  },
  {
    name: "eval-dataset-preprocess",
    route: `${R}/evals/datasets/eds_1`,
    ops: aiObsOps,
    play: async (page) => {
      await page.getByRole("button", { name: "Preprocess", exact: true }).click();
      await page.getByRole("button", { name: "Dry run" }).click();
      await page.getByRole("list", { name: "Dry run on the first 10 items" }).waitFor();
    },
  },
  {
    name: "eval-dataset-external",
    route: `${R}/evals/datasets/eds_1`,
    ops: aiObsOps,
    click: "External preprocess",
  },
  { name: "jobs-batches", route: `${R}/jobs`, ops: aiObsOps },
  { name: "jobs-files", route: `${R}/jobs?view=files`, ops: aiObsOps },
  { name: "jobs-videos", route: `${R}/jobs?view=videos`, ops: aiObsOps },
  { name: "status", route: `${R}/status`, ops: aiObsOps },
];
