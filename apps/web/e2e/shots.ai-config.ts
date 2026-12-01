// Screenshot fixtures of the AI proxy configuration pages (OXU-344): providers, models, catalog, presets, routing,
// guardrails, keys, budgets and limits, search providers, AI settings. Realistic, deterministic data.
import type { Shot } from "./shots.manifest";

const ago = (mins: number) => new Date(Date.now() - mins * 60_000).toISOString();
const ahead = (mins: number) => new Date(Date.now() + mins * 60_000).toISOString();
const base = "/acme/app/production/ai";

const settings = {
  supports_stream: true,
  supports_responses: false,
  supports_batch: false,
  zdr: false,
  no_train: false,
};

const provider = (
  id: string,
  slug: string,
  name: string,
  api_type: string,
  base_url: string,
  over: Record<string, unknown> = {},
) => ({
  id,
  slug,
  name,
  api_type,
  base_url,
  auth: "default",
  headers: {},
  settings,
  owner: "project",
  org_id: "org_acme",
  project_id: "prj_app",
  env_id: null,
  script_id: null,
  disabled: false,
  disabled_in: null,
  overridden_by: null,
  has_key: true,
  key: {
    secret_id: `sec_${slug}`,
    secret_name: `ai_provider_${slug}_key`,
    values: [
      {
        env_id: "env_production",
        fingerprint: `sk-…${id.slice(-4)}`,
        version: 3,
        updated_at: ago(60 * 24 * 12),
      },
    ],
  },
  created_at: ago(60 * 24 * 90),
  updated_at: ago(60 * 24 * 3),
  ...over,
});

const PROVIDERS = [
  provider("prv_01a1", "openrouter", "OpenRouter", "openrouter", "https://openrouter.ai/api/v1", {
    owner: "org",
    project_id: null,
  }),
  provider("prv_02b2", "anthropic", "Anthropic", "anthropic", "https://api.anthropic.com"),
  provider("prv_03c3", "openai", "OpenAI", "openai", "https://api.openai.com/v1", {
    settings: {
      ...settings,
      supports_responses: true,
      supports_batch: true,
      drop_params: ["seed"],
    },
    param_corrections: {
      "gpt-5.1": {
        max_tokens_param: "max_completion_tokens",
        drop_params: ["temperature"],
        at: ago(60 * 5),
        warning: "params: max_tokens sent as max_completion_tokens (the model rejects max_tokens)",
      },
      "gpt-6-luna": {
        force_reasoning_effort: "none",
        at: ago(60 * 26),
        warning: "params: reasoning_effort sent as none (the model refuses low here)",
      },
    },
  }),
  provider(
    "prv_04d4",
    "local-vllm",
    "vLLM on gpu-box-01 (Llama 3.3 70B, int8 quantized)",
    "openai",
    "http://gpu-box-01.internal:8000/v1",
    {
      has_key: false,
      key: null,
      env_id: "env_production",
    },
  ),
  provider(
    "prv_05e5",
    "vertex",
    "Vertex AI (custom script)",
    "custom",
    "https://europe-west4-aiplatform.googleapis.com",
    {
      script_id: "scr_vertex",
      disabled: true,
    },
  ),
];

const target = (
  upstream_model: string,
  state: string,
  up30m: number | null,
  up30d: number | null,
  n: number,
) => ({
  upstream_model,
  state,
  status: 200,
  factor: 1,
  incidents: [],
  requests_last_30d: n,
  uptime_last_30m: up30m,
  uptime_last_30d: up30d,
});

const STATUS = {
  status: "degraded",
  providers: [
    {
      provider_id: "prv_01a1",
      slug: "openrouter",
      api_type: "openrouter",
      status: "operational",
      usable: true,
      unusable_reason: null,
      targets: [
        target("anthropic/claude-sonnet-4.5", "closed", 1, 0.9993, 182_410),
        target("openai/gpt-5-mini", "closed", 1, 0.998, 64_002),
      ],
    },
    {
      provider_id: "prv_02b2",
      slug: "anthropic",
      api_type: "anthropic",
      status: "degraded",
      usable: true,
      unusable_reason: null,
      targets: [target("claude-sonnet-4-5", "half_open", 0.94, 0.991, 48_120)],
    },
    {
      provider_id: "prv_03c3",
      slug: "openai",
      api_type: "openai",
      status: "operational",
      usable: true,
      unusable_reason: null,
      targets: [
        target("gpt-5-mini", "closed", 1, 0.9999, 12_544),
        target("text-embedding-3-small", "closed", 1, 1, 902_311),
      ],
    },
    {
      provider_id: "prv_04d4",
      slug: "local-vllm",
      api_type: "openai",
      status: "down",
      usable: true,
      unusable_reason: null,
      targets: [target("llama-3.3-70b", "open", 0.2, 0.87, 3_901)],
    },
    {
      provider_id: "prv_05e5",
      slug: "vertex",
      api_type: "custom",
      status: "down",
      usable: false,
      unusable_reason: "no deployed conversion script in production",
      targets: [],
    },
  ],
};

const mapping = (
  env_id: string,
  targets: [string, string, number, number][],
  over: Record<string, unknown> = {},
) => ({
  env_id,
  targets: targets.map(([provider_id, upstream_model, priority, weight]) => ({
    provider_id,
    upstream_model,
    priority,
    weight,
    max_rpm: null,
    forward_provider_prefs: false,
    params_override: {},
  })),
  strategy: "priority_weighted",
  sticky: true,
  on_client_abort: "cancel",
  on_client_abort_when: null,
  total_timeout_ms: 600_000,
  retry: {
    max_attempts: 2,
    per_attempt_timeout_ms: 60_000,
    ttfb_timeout_ms: 30_000,
    retry_on: ["rate_limited", "upstream_error", "upstream_timeout"],
  },
  response_cache: { enabled: false, ttl_s: 3600 },
  updated_at: ago(300),
  ...over,
});

const alias = (
  slug: string,
  kind: string,
  description: string | null,
  mappings: unknown[],
  over: Record<string, unknown> = {},
) => ({
  id: `mal_${slug}`,
  slug,
  kind,
  description,
  usage_description: null,
  tags: [],
  requires: [],
  default_params: {},
  reserved: false,
  mappings,
  project_id: "prj_app",
  inserted_at: ago(60 * 24 * 40),
  updated_at: ago(60 * 7),
  ...over,
});

const SMART = alias(
  "smart",
  "chat",
  "Best quality for the support assistant and summaries",
  [
    mapping("env_production", [
      ["prv_01a1", "anthropic/claude-sonnet-4.5", 0, 3],
      ["prv_02b2", "claude-sonnet-4-5", 0, 1],
      ["prv_03c3", "gpt-5-mini", 1, 1],
    ]),
    mapping("env_staging", [["prv_01a1", "anthropic/claude-sonnet-4.5", 0, 1]]),
  ],
  {
    usage_description:
      "Long answers that need reasoning over the customer's history; not for autocomplete.",
    tags: ["support", "tier-1"],
    requires: ["tools", "json_schema"],
    default_params: { temperature: 0.3, max_tokens: 2048 },
  },
);

const ALIASES = [
  SMART,
  alias("fast", "chat", "Low latency for autocomplete and classification", [
    mapping("env_production", [["prv_03c3", "gpt-5-mini", 0, 1]], {
      strategy: "lowest_latency",
      sticky: false,
    }),
  ]),
  alias("embed", "embedding", "Search and clustering embeddings", [
    mapping("env_production", [["prv_03c3", "text-embedding-3-small", 0, 1]]),
    mapping("env_staging", [["prv_03c3", "text-embedding-3-small", 0, 1]]),
    mapping("env_dev", [["prv_03c3", "text-embedding-3-small", 0, 1]]),
  ]),
  alias("ket.decider", "decision", null, [], { reserved: true, id: null }),
  alias("support-assistant-escalation-summarizer-with-a-really-long-alias-name", "chat", null, [
    mapping("env_staging", [["prv_01a1", "openai/gpt-5-mini", 0, 1]]),
  ]),
];

const model = (
  provider_id: string,
  provider_slug: string,
  upstream_model: string,
  data: Record<string, unknown>,
  over: Record<string, unknown> = {},
) => ({
  model: `${provider_slug}/${upstream_model}`,
  provider_id,
  provider_slug,
  upstream_model,
  origin: "sync",
  overridden: false,
  direct_access: false,
  direct_access_source: "default",
  on_client_abort: "cancel",
  effective_from: ago(60 * 24),
  data: { kind: "chat", ...data },
  ...over,
});

const CATALOG = [
  model(
    "prv_01a1",
    "openrouter",
    "anthropic/claude-sonnet-4.5",
    {
      name: "Claude Sonnet 4.5",
      context_window: 1_000_000,
      max_output: 64_000,
      price_input: 3_000_000,
      price_output: 15_000_000,
      price_cache_read: 300_000,
      capabilities: ["tools", "vision", "pdf", "json_schema", "reasoning"],
    },
    { direct_access: true, direct_access_source: "explicit" },
  ),
  model("prv_01a1", "openrouter", "openai/gpt-5-mini", {
    name: "GPT-5 mini",
    context_window: 400_000,
    max_output: 128_000,
    price_input: 250_000,
    price_output: 2_000_000,
    capabilities: ["tools", "vision", "json_schema", "reasoning"],
  }),
  model(
    "prv_02b2",
    "anthropic",
    "claude-haiku-4-5",
    {
      name: "Claude Haiku 4.5",
      context_window: 200_000,
      max_output: 64_000,
      price_input: 1_000_000,
      price_output: 5_000_000,
      capabilities: ["tools", "vision", "pdf"],
    },
    { origin: "shipped" },
  ),
  model(
    "prv_03c3",
    "openai",
    "text-embedding-3-small",
    {
      kind: "embedding",
      name: "text-embedding-3-small",
      context_window: 8191,
      price_input: 20_000,
    },
    { direct_access: true },
  ),
  model(
    "prv_03c3",
    "openai",
    "gpt-image-1",
    {
      kind: "image",
      name: "GPT Image 1",
      price_input: 5_000_000,
      price_image: 40_000,
    },
    { direct_access_source: "explicit", on_client_abort: null },
  ),
  model(
    "prv_04d4",
    "local-vllm",
    "llama-3.3-70b",
    {
      name: "Llama 3.3 70B (local)",
      context_window: 131_072,
      price_input: 0,
      price_output: 0,
      capabilities: ["tools"],
    },
    { origin: "override", overridden: true, on_client_abort: "drain" },
  ),
  model("prv_01a1", "openrouter", "ket/decider-small", {
    kind: "decision",
    name: "Ket decider (small)",
    price_input: 50_000,
    price_output: 0,
  }),
];

const PRESETS = [
  {
    id: "rps_support",
    name: "support-bot",
    description: "Customer support assistant with the help center tone",
    note: null,
    version: 7,
    latest_version: 7,
    template: {
      model: "smart:thinking",
      system:
        "You are Acme's support assistant. Answer from the help center articles you are given. Be concise and friendly; if you are not sure, offer to hand the conversation to a human.",
      params: { temperature: 0.2, max_tokens: 1024 },
      plugins: [{ id: "web" }],
      transforms: ["middle-out"],
      guardrails: ["grd_pii"],
      log_level: "metadata",
    },
    labels: [
      { env_id: "env_production", label: "production", version: 6, updated_at: ago(60 * 24 * 2) },
      { env_id: "env_production", label: "canary", version: 7, updated_at: ago(90) },
      { env_id: "env_staging", label: "production", version: 7, updated_at: ago(60) },
    ],
    project_id: "prj_app",
    inserted_at: ago(60 * 24 * 60),
    updated_at: ago(90),
  },
  {
    id: "rps_summary",
    name: "ticket-summary",
    description: "One-paragraph summaries for the agent inbox",
    note: null,
    version: 2,
    latest_version: 2,
    template: { model: "fast", params: { max_tokens: 300 } },
    labels: [
      { env_id: "env_production", label: "production", version: 2, updated_at: ago(60 * 24 * 9) },
    ],
    project_id: "prj_app",
    inserted_at: ago(60 * 24 * 30),
    updated_at: ago(60 * 24 * 9),
  },
  {
    id: "rps_extract",
    name: "invoice-extractor",
    description: null,
    note: null,
    version: 1,
    latest_version: 1,
    template: { system: "Extract the invoice fields as JSON." },
    labels: [],
    project_id: "prj_app",
    inserted_at: ago(60 * 5),
    updated_at: ago(60 * 5),
  },
];

const VERSIONS = [7, 6, 5, 4, 3, 2, 1].map((v) => ({
  version: v,
  note:
    v === 7
      ? "Ask for the order number before refunds"
      : v === 6
        ? "Use the thinking variant"
        : v === 3
          ? null
          : `Tone tweaks ${v}`,
  template: {
    ...PRESETS[0].template,
    ...(v < 6 ? { model: "smart" } : {}),
    ...(v < 4 ? { plugins: [] } : {}),
  },
  inserted_at: ago(60 * 24 * (8 - v) * 3),
}));

const RULES = [
  [
    "rtr_1",
    "Long prompts to the 1M context model",
    "request.est_input_tokens > 150000",
    { route: "openrouter/anthropic/claude-sonnet-4.5" },
    true,
  ],
  [
    "rtr_2",
    "Free tier gets the fast model",
    '"free" in user.cohorts && request.model == "smart"',
    { route: "fast:floor" },
    true,
  ],
  [
    "rtr_3",
    "Block raw GPT for browser keys",
    'key.kind == "vk" && request.model == "openai/gpt-5"',
    { deny: "model_not_allowed", message: "Use an alias" },
    true,
  ],
  [
    "rtr_4",
    "Tag streamed tool calls",
    "request.stream && request.has_tools",
    { params: { metadata: { route: "tools" } } },
    false,
  ],
].map(([id, name, when, then, enabled], i) => ({
  id,
  name,
  when,
  then,
  enabled,
  position: i,
  env_id: "env_production",
  inserted_at: ago(60 * 24 * 20),
  updated_at: ago(60 * 24 * (i + 1)),
}));

const GUARDRAILS = [
  ["grd_pii", "Redact personal data in prompts", "pii", "pre", "redact", {}, {}],
  [
    "grd_cards",
    "Block card numbers in answers",
    "regex_deny",
    "post",
    "block",
    { patterns: ["\\b(?:\\d[ -]*?){13,16}\\b"] },
    {},
  ],
  [
    "grd_tokens",
    "Cap prompts at 200k tokens",
    "max_input_tokens",
    "pre",
    "route:openrouter/anthropic/claude-sonnet-4.5",
    { max: 200_000 },
    {},
  ],
  [
    "grd_mod",
    "Moderate the community assistant",
    "moderation",
    "pre",
    "block",
    { mode: "classifier", model: "ket-guard" },
    { models: ["community"] },
  ],
  [
    "grd_inj",
    "Prompt injection heuristic",
    "prompt_injection_heuristic",
    "pre",
    "flag",
    { threshold: 0.8 },
    {},
  ],
].map(([id, name, check_kind, stage, action, config, applies_to], i) => ({
  id,
  name,
  check_kind,
  stage,
  action,
  config,
  applies_to,
  stream_mode: "flag",
  enabled: i !== 4,
  position: i,
  env_id: "env_production",
  inserted_at: ago(60 * 24 * 30),
  updated_at: ago(60 * 24 * i),
}));

const BUDGETS = [
  [
    "bud_env",
    "Production monthly spend",
    "env",
    null,
    "month",
    2_500_000_000,
    null,
    "strict",
    "block",
    [50, 80, 100],
  ],
  [
    "bud_ios",
    "iOS app daily",
    "key",
    "vk_ios",
    "day",
    40_000_000,
    null,
    "soft",
    "downgrade:fast",
    [80],
  ],
  ["bud_user", "Per user per day", "user", null, "day", 1_000_000, null, "soft", "block", [100]],
  [
    "bud_tokens",
    "Embeddings tokens",
    "alias",
    "embed",
    "hour",
    null,
    50_000_000,
    "soft",
    "notify",
    [90],
  ],
].map(
  ([
    id,
    name,
    scope,
    scope_id,
    period,
    limit_cost_micros,
    limit_tokens,
    mode,
    action,
    alert_thresholds,
  ]) => ({
    id,
    name,
    scope,
    scope_id,
    period,
    limit_cost_micros,
    limit_tokens,
    mode,
    action,
    alert_thresholds,
    enabled: true,
    env_id: "env_production",
    inserted_at: ago(60 * 24 * 30),
    updated_at: ago(60 * 24 * 2),
  }),
);

const SPENT: Record<string, [number, number, number | null, boolean]> = {
  bud_env: [1_612_440_000, 182_000_000, 64, false],
  bud_ios: [41_250_000, 3_100_000, 103, true],
  bud_user: [220_000, 18_000, 22, false],
  bud_tokens: [1_200_000, 42_810_000, 86, false],
};

const VKS = [
  {
    id: "vk_ios",
    name: "iOS app",
    display_prefix: "ket_vk_7Hq2",
    allowed_aliases: ["smart", "fast"],
    allow_raw_models: false,
    allowed_origins: [],
    callback_hosts: [],
    bound_user_id: null,
    require_user_token: true,
    budget_id: "bud_ios",
    rate_limits: { rpm: 600, tpm: 400_000 },
    expires_at: null,
    last_used_at: ago(2),
    revoked: false,
    inserted_at: ago(60 * 24 * 50),
  },
  {
    id: "vk_web",
    name: "Marketing site chat widget",
    display_prefix: "ket_vk_Pp91",
    allowed_aliases: ["fast"],
    allow_raw_models: false,
    allowed_origins: ["https://acme.com", "https://www.acme.com"],
    callback_hosts: [],
    bound_user_id: null,
    require_user_token: false,
    budget_id: null,
    rate_limits: { rpm: 60, concurrency: 4 },
    expires_at: ahead(60 * 24 * 21),
    last_used_at: ago(60 * 3),
    revoked: false,
    inserted_at: ago(60 * 24 * 20),
  },
  {
    id: "vk_eval",
    name: "Nightly eval runner",
    display_prefix: "ket_vk_Zx03",
    allowed_aliases: [],
    allow_raw_models: true,
    allowed_origins: [],
    callback_hosts: ["ci.acme.internal"],
    bound_user_id: null,
    require_user_token: false,
    budget_id: "bud_env",
    rate_limits: {},
    expires_at: null,
    last_used_at: null,
    revoked: false,
    inserted_at: ago(60 * 24 * 3),
  },
  {
    id: "vk_old",
    name: "Old Android build",
    display_prefix: "ket_vk_Lm55",
    allowed_aliases: ["smart"],
    allow_raw_models: false,
    allowed_origins: [],
    callback_hosts: [],
    bound_user_id: null,
    require_user_token: false,
    budget_id: null,
    rate_limits: {},
    expires_at: null,
    last_used_at: ago(60 * 24 * 40),
    revoked: true,
    inserted_at: ago(60 * 24 * 200),
  },
];

const RATE_LIMITS = [
  ["rl_key", "Per key", "key", null, 1200, 2_000_000, 20, true],
  ["rl_user", "Per end user", "user", null, 30, 120_000, 2, false],
  ["rl_env", "Whole environment", "env", null, 6000, 20_000_000, null, true],
].map(([id, name, scope, scope_id, rpm, tpm, concurrency, global]) => ({
  id,
  name,
  scope,
  scope_id,
  rpm,
  tpm,
  concurrency,
  global,
  enabled: true,
  env_id: "env_production",
  inserted_at: ago(60 * 24 * 10),
  updated_at: ago(60 * 24),
}));

const SEARCH = [
  ["web", "exa", "https://api.exa.ai", true, false, 5, 5000],
  ["news", "tavily", "https://api.tavily.com", true, false, 8, 8000],
  ["internal", "searxng", "http://searxng.internal:8080", false, false, null, 0],
  ["brave-backup", "brave", "https://api.search.brave.com", false, true, 10, 3000],
].map(([slug, kind, base_url, has_key, disabled, max_results, price_micros]) => ({
  slug,
  kind,
  base_url,
  has_key,
  disabled,
  max_results,
  price_micros,
  project_id: "prj_app",
  updated_at: ago(60 * 24),
}));

const page = (key: string, rows: unknown[]) => ({ [key]: rows, next: null });
const providers = { "ai_providers.list": page("providers", PROVIDERS), "ai_status.get": STATUS };
// a long catalog served 50 at a time with a total, for the paging footer (owner item 3f)
const catalogPage = (i: Record<string, unknown>) => {
  const from = Number(i.after ?? 0);
  const rows = Array.from({ length: Math.min(50, 137 - from) }, (_, n) => {
    const m = CATALOG[(from + n) % CATALOG.length];
    return {
      ...m,
      model: `${m.model}-${from + n}`,
      upstream_model: `${m.upstream_model}-${from + n}`,
    };
  });
  return { models: rows, next: from + 50 < 137 ? String(from + 50) : null, total: 137 };
};
// the catalog filtered the way the server filters it (the model fields ask per provider and typed text)
const catalog = (i: Record<string, unknown>) =>
  page(
    "models",
    CATALOG.filter(
      (m) =>
        (!i.provider_id || m.provider_id === i.provider_id) &&
        (!i.q || m.upstream_model.includes(String(i.q))),
    ),
  );
const IMPORT_SOURCES = page("providers", [
  { id: "anthropic", name: "Anthropic", api: null, doc: null, models: 24 },
  {
    id: "crossmodel",
    name: "CrossModel",
    api: "https://api.crossmodel.ai/v1",
    doc: null,
    models: 76,
  },
  {
    id: "deepinfra",
    name: "Deep Infra",
    api: "https://api.deepinfra.com/v1/openai",
    doc: null,
    models: 143,
  },
  {
    id: "openrouter",
    name: "OpenRouter",
    api: "https://openrouter.ai/api/v1",
    doc: null,
    models: 412,
  },
]);
const IMPORTED = [
  ["anthropic/claude-haiku-4-5", 200_000, 1_000_000, 5_000_000],
  ["deepseek/deepseek-v4-pro", 1_048_576, 435_000, 870_000],
  ["openai/gpt-4o-mini", 128_000, 150_000, 600_000],
  ["openai/gpt-5.5", 400_000, 1_250_000, 10_000_000],
  ["qwen/qwen3.8-flash", 1_000_000, 50_000, 400_000],
  ["tencent/hy3", 262_144, 160_000, 640_000],
  ["tencent/hy4-flash", 1_048_576, 80_000, 320_000],
  ["x-ai/grok-4.7", 2_000_000, 3_000_000, 15_000_000],
] as const;
const importPlan = (i: Record<string, unknown>) => {
  const keep = i.keep_prefix !== false;
  const over = i.on_conflict === "overwrite";
  const models = IMPORTED.map(([id, ctx, pin, pout]) => {
    const exists = id === "openai/gpt-4o-mini" || id === "tencent/hy3";
    return {
      upstream_model: keep ? id : id.slice(id.indexOf("/") + 1),
      source_model: id,
      status: exists ? (over ? "overwrite" : "skip") : "add",
      existing: exists ? "override" : null,
      data: { kind: "chat", context_window: ctx, price_input: pin, price_output: pout },
    };
  });
  return {
    source: i.source,
    provider_id: i.provider_id,
    dry_run: true,
    added: models.filter((m) => m.status === "add").length,
    overwritten: models.filter((m) => m.status === "overwrite").length,
    skipped: models.filter((m) => m.status === "skip").length,
    models,
  };
};

export const AI_CONFIG_SHOTS: Shot[] = [
  { area: "ai-config", name: "providers", route: `${base}/providers`, ops: providers },
  {
    area: "ai-config",
    name: "provider-request-params",
    route: `${base}/providers`,
    ops: providers,
    play: async (page) => {
      await page.getByRole("table").getByText("OpenAI", { exact: true }).click();
      const group = page.getByRole("dialog").getByRole("group", { name: "Request parameters" });
      await group.getByText("Auto-corrections", { exact: true }).scrollIntoViewIfNeeded();
    },
  },
  {
    area: "ai-config",
    name: "providers-empty",
    route: "/acme/web/dev/ai/providers",
    ops: {
      "ai_providers.list": page("providers", []),
      "ai_status.get": { status: "operational", providers: [] },
    },
  },
  {
    area: "ai-config",
    name: "models",
    route: `${base}/models`,
    ops: { ...providers, "ai_aliases.list": page("aliases", ALIASES) },
  },
  {
    area: "ai-config",
    name: "alias",
    route: `${base}/models/smart`,
    ops: { ...providers, "ai_aliases.get": SMART, "ai_catalog.list": catalog },
  },
  {
    area: "ai-config",
    name: "alias-model-suggestions",
    route: `${base}/models/smart`,
    ops: { ...providers, "ai_aliases.get": SMART, "ai_catalog.list": catalog },
    play: async (page) => {
      await page.getByRole("button", { name: "Add target" }).click();
      const input = page.getByLabel("Model of target 4");
      await input.click();
      await page.getByRole("listbox").waitFor();
    },
  },
  {
    area: "ai-config",
    name: "catalog",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": page("models", CATALOG) },
  },
  {
    area: "ai-config",
    name: "catalog-paged",
    route: `${base}/catalog`,
    widths: [1280, 768],
    ops: { ...providers, "ai_catalog.list": catalogPage },
    play: async (page) => {
      await page.getByText("Showing 50 of 137").waitFor();
      // scrolling to the end loads the next page (infinite scroll) and leaves the count line in view
      await page.locator("#main").evaluate((m) => m.scrollTo(0, m.scrollHeight));
      await page.getByText("Showing 100 of 137").waitFor();
      await page.locator("#main").evaluate((m) => m.scrollTo(0, m.scrollHeight));
      await page.getByText("End of list, 137 rows").waitFor();
    },
  },
  {
    area: "ai-config",
    name: "catalog-pages-mode",
    route: `${base}/catalog`,
    widths: [1280],
    storage: { "ket:grid:ai-catalog": JSON.stringify({ paging: "pages" }) },
    ops: { ...providers, "ai_catalog.list": catalogPage },
    play: async (page) => {
      await page.getByText("1–50 of 137").waitFor();
    },
  },
  {
    area: "ai-config",
    name: "catalog-direct-reset",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": page("models", CATALOG) },
    play: async (page) => {
      await page
        .getByRole("button", { name: "Actions for openrouter/anthropic/claude-sonnet-4.5" })
        .click();
      await page.getByRole("menuitem", { name: "Reset direct access to default" }).waitFor();
    },
  },
  {
    area: "ai-config",
    name: "catalog-add-model",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": catalog },
    click: "Add model",
  },
  {
    area: "ai-config",
    name: "catalog-edit-model",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": catalog },
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for openrouter/openai/gpt-5-mini" }).click();
      await page.getByRole("menuitem", { name: "Edit" }).click();
      await page.getByRole("dialog").waitFor();
      await page.getByRole("button", { name: "Add Release date" }).click();
    },
  },
  {
    area: "ai-config",
    name: "catalog-model-params",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": catalog },
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for openrouter/openai/gpt-5-mini" }).click();
      await page.getByRole("menuitem", { name: "Edit" }).click();
      await page.getByRole("dialog").waitFor();
      await page.getByRole("button", { name: "Add Request parameters" }).click();
    },
  },
  {
    area: "ai-config",
    name: "catalog-remove-model",
    route: `${base}/catalog`,
    ops: { ...providers, "ai_catalog.list": catalog },
    play: async (page) => {
      await page.getByRole("button", { name: "Actions for local-vllm/llama-3.3-70b" }).click();
      await page.getByRole("menuitem", { name: "Remove" }).click();
      await page.getByRole("alertdialog").waitFor();
    },
  },
  {
    area: "ai-config",
    name: "catalog-import",
    route: `${base}/catalog`,
    ops: {
      ...providers,
      "ai_catalog.list": page("models", CATALOG),
      "ai_catalog.import_sources": IMPORT_SOURCES,
      "ai_catalog.import": importPlan,
    },
    click: "Add models to provider",
    play: async (page) => {
      await page.getByRole("combobox", { name: "From models.dev" }).click();
      await page.getByRole("option", { name: /CrossModel/ }).click();
      await page.getByRole("combobox", { name: "To provider" }).click();
      await page.getByRole("option", { name: "openai" }).click();
      await page.getByRole("checkbox", { name: /Overwrite/ }).click();
      await page.getByText("Overwrites").first().waitFor();
    },
  },
  {
    area: "ai-config",
    name: "presets",
    route: `${base}/presets`,
    ops: { "ai_presets.list": page("presets", PRESETS) },
  },
  {
    area: "ai-config",
    name: "preset",
    route: `${base}/presets/rps_support`,
    ops: { "ai_presets.get": PRESETS[0], "ai_presets.versions": page("versions", VERSIONS) },
  },
  {
    area: "ai-config",
    name: "routing",
    route: `${base}/routing`,
    ops: { "ai_routing_rules.list": page("rules", RULES) },
  },
  {
    area: "ai-config",
    name: "routing-empty",
    route: "/acme/app/staging/ai/routing",
    ops: { "ai_routing_rules.list": page("rules", []) },
  },
  {
    area: "ai-config",
    name: "guardrails",
    route: `${base}/guardrails`,
    ops: { "ai_guardrails.list": page("guardrails", GUARDRAILS) },
  },
  {
    area: "ai-config",
    name: "guardrail-requested-models",
    route: `${base}/guardrails`,
    ops: { "ai_guardrails.list": page("guardrails", GUARDRAILS) },
    play: async (page) => {
      await page.getByRole("button", { name: "New guardrail" }).first().click();
      const sheet = page.getByRole("dialog");
      await sheet.getByLabel("Requested models 1").fill("support-chat");
      await sheet.getByRole("button", { name: "Add model" }).click();
      await sheet.getByLabel("Requested models 2").fill("openai/gpt-5-mini");
      await sheet.getByLabel("Requested models 2").scrollIntoViewIfNeeded();
    },
  },
  {
    area: "ai-config",
    name: "keys",
    route: `${base}/keys`,
    ops: {
      "ai_virtual_keys.list": page("virtual_keys", VKS),
      "ai_budgets.list": page("budgets", BUDGETS),
    },
  },
  {
    area: "ai-config",
    name: "budgets",
    route: `${base}/budgets`,
    ops: {
      "ai_budgets.list": page("budgets", BUDGETS),
      "ai_rate_limits.list": page("rate_limits", RATE_LIMITS),
      "ai_budgets.status": (input: Record<string, unknown>) => {
        const b = BUDGETS.find((x) => x.id === input.id) ?? BUDGETS[0];
        const [cost, tokens, pct, exceeded] = SPENT[b.id as string];
        return {
          budget: b,
          spent: {
            cost_micros: cost,
            tokens,
            requests: Math.round(tokens / 900),
            window_start: ago(60 * 24 * 10),
          },
          used_percent: pct,
          exceeded,
          timezone: "Europe/Rome",
          window_start: ago(60 * 24 * 10),
          window_end: ahead(b.period === "day" ? 60 * 7 : b.period === "hour" ? 34 : 60 * 24 * 20),
        };
      },
    },
  },
  {
    area: "ai-config",
    name: "search-providers",
    route: `${base}/search-providers`,
    ops: { "ai_search_providers.list": page("search_providers", SEARCH) },
  },
  {
    area: "ai-config",
    name: "settings",
    route: `${base}/settings`,
    ops: {
      "ai_settings.get": {
        env_id: "env_production",
        log_level: "metadata",
        body_retention_days: 30,
        redact_patterns: [
          { name: "ORDER_ID", pattern: "ORD-[0-9]{6}" },
          { name: "CUSTOMER", pattern: "cus_[A-Za-z0-9]{14}" },
        ],
        drain_max_ms: 120_000,
        store_media: true,
        media_retention_days: 30,
        media_max_bytes: 536_870_912,
        files_retention_days: null,
        video_job_ttl_min: 120,
      },
      "ai_satisfaction.get_settings": {
        env_id: "env_production",
        enabled: true,
        judge_sample: 0.05,
        confidence_threshold: 0.6,
      },
      "ai_direct_models.get_default": {
        project_id: "prj_app",
        env_id: "env_production",
        project: true,
        env: null,
        effective: true,
      },
      "ai_prompts.get_templating": {
        project_id: "prj_app",
        env_id: "env_production",
        project: "on",
        env: null,
        effective: "on",
      },
      "ai_conversations.get_storage": {
        project_id: "prj_app",
        env_id: "env_production",
        project: true,
        env: false,
        effective: false,
      },
    },
  },
];
