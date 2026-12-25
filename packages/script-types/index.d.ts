// @ket/script-types — Ket script API, apiVersion "2026-11".
// Ambient globals in every Ket script. Members camelCase; data keys verbatim; times epoch-ms.
export {};

declare global {
  namespace Ket {
    // ───────── JSON & helpers ─────────
    type JsonPrimitive = string | number | boolean | null;
    type JsonValue = JsonPrimitive | JsonValue[] | { [k: string]: JsonValue };
    type JsonObject = { [k: string]: JsonValue };
    type Awaitable<T> = T | Promise<T>;
    type EpochMs = number;
    /** Autocomplete known names but accept any string. */
    type Open<T extends string> = T | (string & {});

    // ───────── Generated registry (augmented by `ket types` in .ket/env.d.ts) ─────────
    interface Register {}
    type RegOf<K extends string, D> = Register extends { [P in K]: infer T } ? T : D;
    type EventMap = RegOf<"events", Record<string, JsonObject>>;
    type EventName = Open<Extract<keyof EventMap, string>>;
    type EventProps<N extends string> = N extends keyof EventMap ? EventMap[N] : JsonObject;
    /** Untyped projects get `any` so plain-JS scripts (the owner's examples) type-check; `ket types` narrows it. */
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    type ConfigShape = RegOf<"config", Record<string, any>>;
    type SecretName = Open<RegOf<"secrets", string>>;
    type ModelAlias = Open<RegOf<"models", string>>;
    type ClientSlug = Open<RegOf<"clients", string>>;
    /** Project registries (01 §4.8): built-ins plus project-defined keys; never a closed union. */
    type PlatformKey = Open<RegOf<"platforms", "web" | "ios" | "android" | "server" | "desktop" | "other">>;
    type DeviceType = Open<RegOf<"deviceTypes", "desktop" | "mobile" | "tablet" | "bot" | "server" | "other">>;
    type FeedbackSource = Open<RegOf<"feedbackSources", "widget" | "api" | "crash_dialog" | "survey" | "estimated" | "email">>;
    /** Time windows (01 §4.9): calendar-aligned in the project timezone, week starts Monday. */
    type WindowUnit = "minute" | "hour" | "day" | "week" | "month" | "year";
    type ConnectorKind = "postgres" | "mysql" | "redis" | "mongodb" | "sqlite" | "clickhouse" | "http" | "prometheus" | "loki" | "tempo";
    /** "untyped" (no generated types) resolves to the intersection client, checked at runtime. */
    type ConnectorMap = RegOf<"connectors", Record<string, "untyped">>;
    type UserKvShape = RegOf<"userKv", Record<string, JsonValue>>;
    type UserProps = RegOf<"userProps", Record<string, JsonValue>>;
    type FlagMap = RegOf<"flags", Record<string, FlagValue>>;
    /** Boolean, multivariate (string), number and JSON (remote config) flags. */
    type FlagValue = JsonValue;
    type ComputedMap = RegOf<"computed", Record<string, JsonValue>>;
    type CohortKey = Open<RegOf<"cohorts", string>>;

    // ───────── Registration ─────────
    // Every hook property below is an accessor pair: `get x(): HookPoint<C>; set x(h: HookSlot<C, R>)`. Assigning registers the
    // sync variant; `x.background = …` registers the async one (R-5). Requires TypeScript ≥ 5.1 (unrelated get/set types).
    type Handler<C, R = void> = (ctx: C) => Awaitable<R>;
    interface HookDef<C, R> { readonly __ketHook: true; readonly handler: Handler<C, R>; readonly options: HookOptions<C>; }
    /** What a hook property accepts: a function, a hook(...) definition, or undefined to unregister. */
    type HookSlot<C, R = void> = Handler<C, R> | HookDef<C, R> | undefined;
    /** Reading a hook property returns its HookPoint. Assigning to the property registers the sync (awaited) variant;
     *  assigning to `.background` registers the async variant, which is never awaited and whose return value is ignored (R-5, §6.2). */
    interface HookPoint<C> { background: HookSlot<C> }
    /** A ctx path a cached hook result depends on (§6.4). Validated per hook family at manifest extraction. */
    type HookDep =
      | "user" | "user.props" | `user.props.${string}` | "user.flags" | `user.flags.${string}`
      | "user.kv" | `user.kv.${string}` | "user.cohorts" | "user.counts"
      | "conversation" | `conversation.${string}` | `request.${string}` | `input.${string}`
      | "config" | `config.${string}` | "env";
    interface HookOptions<C = unknown> {
      timeoutMs?: number;
      /** `.background` registrations only: run durably (retried, at-least-once, §10). Always-durable families ignore it. */
      durable?: boolean;
      /** durable only, 1..20, default 5 */
      maxAttempts?: number;
      /** lower runs first; default 100 */
      priority?: number;
      /** Prefilter evaluated server-side before invoking (KEX, 05 §3), e.g. "event.props.plan == 'free'" or "user.verified". */
      when?: string;
      /** 0..1 deterministic sampling on the trigger id */
      sample?: number;
      /** Sync hooks with a result only: cache the result (return value + returned effects) until one of these ctx paths
       *  changes, the script is redeployed or cacheTtlMs ends (§6.4, R-27). Declaring deps makes the bridge read-only.
       *  Anything else the handler reads (time, net.fetch bodies, ctx.config without "config") can be stale until the TTL. */
      deps?: ReadonlyArray<HookDep>;
      /** with deps: max age of a cached result in ms, 1000..604800000 (7 d), default 86400000 (24 h) */
      cacheTtlMs?: number;
      /** Loaded into ctx before invoking, so no bridge round trip is needed.
       *  props: wait up to 5 ms for the cached profile (default true for ai.onRequest.* and flags.evaluate:*, false elsewhere);
       *  if it is not ready, ctx.user.propsLoaded = false and ctx.user.props = {}. eventCounts fill ctx.user.counts. */
      prefetch?: { kv?: ReadonlyArray<Extract<keyof UserKvShape, string>>; eventCounts?: ReadonlyArray<string>; props?: boolean };
      /** Sync hooks that allow it (ai.onRequest.beforeSend): "closed" turns errors/timeouts into a blocked request. */
      onError?: "open" | "closed";
      /** cron only: run missed schedules after downtime */
      catchUp?: boolean;
      /** ai.* hooks only: include full request messages in ctx.request.messages (else []; lastUserMessage is always present). Keeps invoke bodies <= 16 KB. */
      needs?: ReadonlyArray<"messages">;
      /** http.route only: who may call it (default "sk"; "pk_verified" needs a ket-user-token for a pk). */
      auth?: "sk" | "pk" | "pk_verified";
      /** http.route only: CORS of the actual response (Origin echoed when listed; preflights are answered by the edge). */
      cors?: { origins: ReadonlyArray<string>; credentials?: boolean; expose?: ReadonlyArray<string> };
      /** http.route only: a token bucket per caller on top of the key's limit; 429 with Retry-After when empty. */
      rateLimit?: { perSecond: number; burst?: number; by?: "ip" | "key" | "user" };
    }
    interface Capabilities {
      kv?: "read" | "write";
      users?: "read" | "write";
      events?: ReadonlyArray<EventName> | "*";               // names this script may trigger
      connectors?: { [name: string]: "read" | "write" };
      computed?: "read" | "write";
      jobs?: boolean;
      ai?: ReadonlyArray<"decide" | "complete" | "prompts">;
      flags?: "read" | "override" | "write";
      offers?: boolean;                                       // ctx.user.offers.grant / revoke
      journeys?: boolean;                                     // journeys.enroll (permission messaging:send, R-28)
      messaging?: boolean;                                    // messaging.send: transactional sends (permission messaging:send, R-28)
      pii?: boolean;                                          // receive raw PII-tagged props (else masked)
      experiments?: "read" | "write";                     // read: get/list/results/compute/power; write: analyze/start/stop/conclude
      policies?: "read" | "write";                        // policies.policy(k): read = assignment/explain, write = update (05 §8.6)
      insights?: "read";                                  // insights.run / insights.export of saved insights and dashboards (R-33, 15 §10)
      notify?: ReadonlyArray<string> | "*";               // integrations utils.notify may send through (12 §2.5)
      adSpend?: "read" | "write";                         // utils.adSpend: read = query, write = upsert and the source's state (22 §9.4)
      annotations?: "read" | "write";                     // utils.annotations: read = list, write = create/update/delete (22 §20)
      legal?: "read" | "write";                           // utils.legal: read = documents, status; write = issue, send (22 §18)
      metrics?: "read";                                   // utils.metrics: KRM series, PromQL and monitors (26 §15.2)
      railway?: "read" | "admin";                         // utils.railway: read = status, replicas, edge logs, scale preview; admin = scale.apply (27 §18.1; `all` gives read)
      ketPeers?: { [name: string]: "read" | "write" };    // utils.ket.connect(name): write also runs Ops that are not reads (21 §10)
      obs?: "read";                                       // utils.obs: obs.query, PromQL, LogQL, TraceQL (21 §10); includes metrics: "read"
      cloudflare?: "read" | "admin";                      // utils.cloudflare: read = destinations, workers, edge log, Logpush jobs; admin = setWorkerExport (28 §18.1; `all` gives read)
      // No net or secrets entries: any host and any project secret are allowed (R-1, §5.5, §11).
    }

    // ───────── Common context ─────────
    interface Invocation {
      readonly id: string;                 // inv_…
      readonly hook: string;               // e.g. "events.trigger:signup"
      readonly attempt: number;            // 1-based; >1 only for durable retries
      readonly idempotencyKey: string;     // stable across retries
      readonly deadlineAt: EpochMs;
      readonly scriptVersion: string;      // scv_…
      readonly deployment: string | null;  // dpl_… (null in tests)
      readonly depth: number;              // events.trigger chain depth
      readonly dryRun: boolean;            // replay/test: writes are captured, not applied
    }
    interface Logger {
      debug(msg: string, attrs?: JsonObject): void; info(msg: string, attrs?: JsonObject): void;
      warn(msg: string, attrs?: JsonObject): void;  error(msg: string, attrs?: JsonObject): void;
    }
    interface BaseContext {
      readonly invocation: Invocation;
      readonly env: { readonly id: string; readonly slug: string; readonly kind: "production" | "staging" | "development" | "custom" };
      readonly project: { readonly id: string; readonly slug: string; readonly timezone: string };
      /** Dashboard config vars for this env (typed by `ket types`). */
      readonly config: Readonly<ConfigShape>;
      readonly models: ModelRegistry;
      readonly clients: ClientRegistry;
      /** The end user this invocation is about, or null. id/appId/verified are always present synchronously when a user is known. */
      readonly user: HookUser | null;
      /** Data passed by events.trigger(name, ctxOrOptions) from the invoking script, else {}. */
      readonly data: Readonly<JsonObject>;
      readonly log: Logger;
      /** Keep work running after the handler returns (bounded by the async budget). */
      waitUntil(p: Promise<unknown>): void;
      /** Serializable snapshot (what events.trigger(name, ctx) forwards as data). Excludes config and secrets. */
      toJSON(): JsonObject;
      /** Direct chat inference through the Ket AI proxy (R-29, 04 §16.1): a full OpenAI Chat Completions body in, the full
       *  chat.completion object out. Routing, budgets, guardrails and logging (origin "script") apply; no streaming
       *  (`stream: true` is invalid_input). Needs `ai: ["complete"]`. Unsupported params are dropped and listed in `ket.droppedParams`. */
      textModelInference(model: ModelRef | ModelAlias | string, request: ChatCompletionRequest, opts?: { timeoutMs?: number }): Promise<ChatCompletion>;
      /** Embeddings through the Ket AI proxy (R-29): OpenAI embeddings body in, the OpenAI list object out (float vectors). Needs `ai: ["complete"]`. */
      embeddingModelInference(model: ModelRef | ModelAlias | string, request: EmbeddingRequest, opts?: { timeoutMs?: number }): Promise<EmbeddingResult>;
    }

    // ───────── Direct model inference (R-29): OpenAI wire shapes, snake_case as on the wire ─────────
    type ChatContentPart =
      | { readonly type: "text"; readonly text: string }
      | { readonly type: "image_url"; readonly image_url: { readonly url: string; readonly detail?: "auto" | "low" | "high" } }
      | { readonly type: "input_audio"; readonly input_audio: { readonly data: string; readonly format: "wav" | "mp3" } }
      | { readonly type: "file"; readonly file: { readonly file_data?: string; readonly filename?: string } };
    interface ChatToolCall { readonly id: string; readonly type: "function"; readonly function: { readonly name: string; readonly arguments: string } }
    type ChatMessage =
      | { readonly role: "system" | "developer"; readonly content: string | ReadonlyArray<{ readonly type: "text"; readonly text: string }>; readonly name?: string }
      | { readonly role: "user"; readonly content: string | ReadonlyArray<ChatContentPart>; readonly name?: string }
      | { readonly role: "assistant"; readonly content: string | null; readonly tool_calls?: ReadonlyArray<ChatToolCall>; readonly name?: string }
      | { readonly role: "tool"; readonly content: string; readonly tool_call_id: string };
    interface ChatCompletionRequest {
      readonly messages: ReadonlyArray<ChatMessage>;
      readonly tools?: ReadonlyArray<{ readonly type: "function"; readonly function: { readonly name: string; readonly description?: string; readonly parameters?: JsonObject; readonly strict?: boolean } }>;
      readonly tool_choice?: "auto" | "none" | "required" | { readonly type: "function"; readonly function: { readonly name: string } };
      readonly parallel_tool_calls?: boolean;
      readonly response_format?: { readonly type: "text" | "json_object" } | { readonly type: "json_schema"; readonly json_schema: { readonly name: string; readonly schema: JsonObject; readonly strict?: boolean } };
      readonly temperature?: number; readonly top_p?: number; readonly max_tokens?: number; readonly max_completion_tokens?: number;
      readonly stop?: string | ReadonlyArray<string>; readonly seed?: number; readonly frequency_penalty?: number; readonly presence_penalty?: number;
      readonly reasoning_effort?: ReasoningEffort; readonly logprobs?: boolean; readonly top_logprobs?: number; readonly n?: number;
      readonly stream?: false;
      /** Any other Chat Completions field passes through (dropped with a warning where the target lacks it, 04 §5.3). */
      readonly [param: string]: unknown;
    }
    /** What Ket adds to an inference result (not part of the OpenAI shape). */
    interface InferenceMeta { readonly requestId: string; readonly model: string; readonly provider: string; readonly costMicros: number; readonly droppedParams: ReadonlyArray<string>; readonly clampedParams: ReadonlyArray<string> }
    interface ChatCompletion {
      readonly id: string; readonly object: "chat.completion"; readonly created: number; readonly model: string;
      readonly choices: ReadonlyArray<{
        readonly index: number;
        readonly message: { readonly role: "assistant"; readonly content: string | null; readonly refusal?: string | null; readonly tool_calls?: ReadonlyArray<ChatToolCall>; readonly reasoning?: string | null };
        readonly finish_reason: "stop" | "length" | "tool_calls" | "content_filter" | null;
        readonly logprobs?: JsonValue;
      }>;
      readonly usage: { readonly prompt_tokens: number; readonly completion_tokens: number; readonly total_tokens: number;
                        readonly prompt_tokens_details?: { readonly cached_tokens?: number }; readonly completion_tokens_details?: { readonly reasoning_tokens?: number } };
      readonly ket: InferenceMeta;
    }
    interface EmbeddingRequest { readonly input: string | ReadonlyArray<string>; readonly dimensions?: number; readonly encoding_format?: "float"; readonly [param: string]: unknown }
    interface EmbeddingResult {
      readonly object: "list"; readonly model: string;
      readonly data: ReadonlyArray<{ readonly object: "embedding"; readonly index: number; readonly embedding: ReadonlyArray<number> }>;
      readonly usage: { readonly prompt_tokens: number; readonly total_tokens: number };
      readonly ket: InferenceMeta;
    }

    // ───────── Registries ─────────
    /** The five adapters (04 §4.2). Providers themselves are registry data (baseUrl, apiKey, apiType), not an enum of vendors. */
    type AiApiType = "openrouter" | "anthropic" | "google" | "openai" | "custom";
    /** Interned per invocation: ctx.models("x") === ctx.models("x"). Identity does not hold across invocations. */
    interface ModelRef {
      readonly alias: ModelAlias | null;   // null for raw passthrough models
      /** "$$ket:alias=<alias>" for alias refs (resolved by the AI proxy at use time, R-27), "raw:<provider>/<model>" for raw models */
      readonly id: string;
      /** the model the alias points to right now ("mdl_…"); informational, never needed to route */
      readonly resolvedId: string;
      readonly provider: string;           // provider slug in the registry (04 §4.1)
      readonly apiType: AiApiType; readonly model: string;
      /** Usage description set in the dashboard; what forDeciding() feeds the decision model. */
      readonly usageDescription: string | null;
      readonly tags: ReadonlyArray<string>; readonly contextWindow: number;
      readonly pricing: { readonly inputPerMTokMicros: number; readonly outputPerMTokMicros: number };
      /** Benchmark data (R-35, 16 §13; planned, #318). Always present; leaves undefined when unlinked. */
      readonly benchmarks: ModelBenchmarks;
      /** Capabilities from the catalog plus Artificial Analysis (R-35; planned, #318). */
      readonly properties: ModelProperties;
      /** The targets (provider endpoints) this model or alias routes to, with provider data (R-35; planned, #318). */
      readonly targets: RankedList<TargetRef>;
    }
    // ── Benchmarks and provider data (R-35, 16 §13; planned: absent until built) ──
    /** Dotted path below an item, e.g. "benchmarks.artificialAnalysis.generic.intelligence", "provider.best.ttftMs", "measured.latencyMs". */
    type MetricPath = string;
    interface BenchmarkSource {
      readonly name: "artificialAnalysis" | "openRouter" | "ket" | "measured";
      readonly url: string | null; readonly version: string | null; readonly fetchedAt: string | null; readonly stale: boolean;
    }
    /** Always present; every leaf is undefined when the model is not linked, the source lacks the value or the install's tier does not include it. */
    interface AaModelBenchmarks {
      readonly linked: boolean; readonly source: BenchmarkSource;
      /** The effort of the linked entry that answered (closest to the request's effort). */
      readonly effort: ReasoningEffort | null;
      readonly generic: {
        readonly intelligence?: number; readonly costPerTask?: number; readonly costToRunIndex?: number;
        readonly outputSpeed?: number; readonly ttftMs?: number; readonly timeToFirstAnswerTokenMs?: number; readonly timePerTaskMs?: number;
        readonly priceInputPerMTok?: number; readonly priceOutputPerMTok?: number; readonly priceBlendedPerMTok?: number;
      };
      readonly topic: {
        readonly legal?: number; readonly financeAndAccounting?: number; readonly strategyAndOps?: number;
        readonly healthcareAndMedical?: number; readonly engineering?: number; readonly economics?: number;
      };
      /** Every named benchmark the tier includes, by AA field key (e.g. aa_briefcase_elo). */
      readonly benches: Readonly<Record<string, number>>;
      /** A named benchmark by AA field key or display name ("AA-Briefcase v1.1"). */
      bench(name: string): number | undefined;
    }
    interface OpenRouterModelBenchmarks {
      readonly linked: boolean; readonly source: BenchmarkSource;
      /** Rank in OpenRouter's daily token rankings (needs an OpenRouter key). */
      readonly popularityRank?: number; readonly weeklyTokens?: number;
      /** Artificial Analysis scores relayed by OpenRouter; used only when the org has no AA install. */
      readonly artificialAnalysis: { readonly intelligence?: number };
    }
    /** A Ket eval published as a benchmark (16 §13.4). */
    interface KetBenchmark { readonly value: number; readonly n: number; readonly runId: string | null; readonly at: string }
    interface ModelBenchmarks {
      readonly artificialAnalysis: AaModelBenchmarks;
      readonly openRouter: OpenRouterModelBenchmarks;
      readonly ket: Readonly<Record<string, KetBenchmark | undefined>>;
      /** Value at a path below benchmarks, e.g. "artificialAnalysis.generic.intelligence"; undefined when missing. */
      get(path: MetricPath): number | undefined;
    }
    interface ModelProperties {
      readonly vision: boolean; readonly visionVideo: boolean; readonly document: boolean; readonly audio: boolean;
      readonly thinking: boolean; readonly thinkingEffort: ReadonlyArray<ReasoningEffort>; readonly tools: boolean; readonly jsonSchema: boolean;
      readonly contextWindow: number;
      readonly artificialAnalysis: {
        readonly openSource?: boolean; readonly creator?: string; readonly releaseDate?: string;
        readonly parametersTotal?: number; readonly parametersActive?: number;
        /** The creator's country (AA Pro); all false when unknown. */
        readonly country: { readonly code?: string; readonly us: boolean; readonly china: boolean; readonly eu: boolean; readonly other: boolean };
      };
    }
    /** Live provider stats of one endpoint (provider × model) from one source; leaves undefined when absent. */
    interface ProviderMetrics {
      readonly outputSpeed?: number; readonly ttftMs?: number; readonly latencyMs?: number; readonly uptime?: number; readonly errorRate?: number;
      readonly priceInputPerMTok?: number; readonly priceOutputPerMTok?: number; readonly contextWindow?: number; readonly quantization?: string;
      readonly samples?: number; readonly source: BenchmarkSource;
    }
    interface ProviderRef {
      readonly slug: string; readonly apiType: AiApiType;
      readonly measured: ProviderMetrics; readonly openRouter: ProviderMetrics; readonly artificialAnalysis: ProviderMetrics;
      /** Per metric: Ket-measured with enough samples, else OpenRouter, else Artificial Analysis; price and context from the catalog (16 §13.5). */
      readonly best: ProviderMetrics & { readonly sources: Readonly<Record<string, BenchmarkSource["name"]>> };
    }
    /** One target (provider endpoint) of a model or alias. `ref` pins exactly this target when returned from a pick hook. */
    interface TargetRef { readonly ref: ModelRef; readonly provider: ProviderRef; readonly upstreamModel: string; readonly weight: number; readonly health: number }
    /** An array with metric helpers. sortBy puts items without the value last; dir defaults to the metric's better direction. */
    interface RankedList<T> extends ReadonlyArray<T> { sortBy(path: MetricPath, dir?: "asc" | "desc"): T[] }
    interface SearchEngineInfo {
      readonly slug: string; readonly kind: string; readonly label: string; readonly capabilities: ReadonlyArray<string>;
      readonly measured: { readonly latencyMs?: number; readonly speed?: number; readonly successRate?: number; readonly costMicros?: number; readonly results?: number; readonly tokens?: number; readonly searches: number };
      /** artificialAnalysis is always present and empty: AA publishes its search index on its website only. */
      readonly benchmarks: { readonly artificialAnalysis: { readonly accuracy?: number; readonly costPerTask?: number; readonly timePerTaskMs?: number }; readonly ket: Readonly<Record<string, KetBenchmark | undefined>> };
    }
    /** The search engine pick (16 §14): a slug, an ordered chain, or either with disableFallbacks. */
    type SearchEnginePick = string | ReadonlyArray<string> | { engine: string; disableFallbacks?: boolean } | { chain: ReadonlyArray<string>; disableFallbacks?: boolean } | undefined;
    interface BenchmarksApi {
      /** Items no other item beats on both metrics ("attractive quadrant"); items missing either value are left out. */
      paretoFront<T>(items: ReadonlyArray<T>, x: MetricPath, y: MetricPath): T[];
      /** A weighted blend of one provider metric over its sources, e.g. {measured: 0.7, openRouter: 0.3}. */
      blend(target: TargetRef, metric: keyof ProviderMetrics, weights: Partial<Record<BenchmarkSource["name"], number>>): number | undefined;
      readonly artificialAnalysis: {
        /** Pareto front of the env's models (or `models`) on two paths relative to benchmarks.artificialAnalysis, e.g. ("generic.intelligence", "generic.costPerTask"). */
        attractiveQuadrant(x: MetricPath, y: MetricPath, models?: ReadonlyArray<ModelRef>): ModelRef[];
      };
    }
    /** Aliases that have a usageDescription, plus a prompt-ready rendering (alias, description, cost tier, latency tier, capabilities). */
    interface DecidingSet { readonly models: ReadonlyArray<ModelRef>; format(): string }
    /** Callable: ctx.models("cheaper"). Returns the same object for the same alias within an invocation (=== works). */
    interface ModelRegistry {
      (alias: ModelAlias): ModelRef;   // throws KetError("unknown_model")
      forDeciding(filter?: { aliases?: ReadonlyArray<ModelAlias>; tags?: ReadonlyArray<string>; requires?: ReadonlyArray<"tools" | "vision" | "reasoning"> }): DecidingSet;
      list(): ModelRef[];
      has(alias: string): boolean;
      // Array helpers over list() (R-35, 16 §13.6; planned, #318); sort returns a new array.
      sort(compare: (a: ModelRef, b: ModelRef) => number): ModelRef[];
      sortBy(path: MetricPath, dir?: "asc" | "desc"): ModelRef[];
      filter(pred: (m: ModelRef) => boolean): ModelRef[];
      find(pred: (m: ModelRef) => boolean): ModelRef | undefined;
      map<U>(fn: (m: ModelRef) => U): U[];
      readonly length: number;
      [Symbol.iterator](): Iterator<ModelRef>;
    }
    /** Callable: ctx.clients("server") returns the slug (throws KetError("unknown_client") on typos), so === works. */
    interface ClientRegistry { (slug: ClientSlug): ClientSlug; list(): ClientSlug[] }

    // ───────── Users & KV ─────────
    interface Device { readonly id: string; readonly os: string | null; readonly osVersion: string | null; readonly browser: string | null;
                       readonly deviceType: DeviceType; readonly lastSeenAt: EpochMs }
    type OsName = Open<"android" | "ios" | "win32" | "macos" | "linux" | "chromeos" | "windows_phone" | "server" | "unknown">;
    /** One platform of a user (02 §9.7): an OS name with its type, last use and the latest client seen on it. */
    interface UserOs { readonly name: OsName; readonly type: "mobile" | "desktop" | "server" | "other"; readonly lastUse: EpochMs;
                       readonly firstUse: EpochMs; readonly eventCount: number; readonly osVersion: string | null;
                       readonly associatedClient: { readonly kind: "browser" | "app" | "server" | "unknown"; readonly lib: string | null;
                                                    readonly libVersion: string | null; readonly browser: string | null;
                                                    readonly browserVersion: string | null; readonly appVersion: string | null;
                                                    readonly deviceModel: string | null } }
    type UserRef = User | { readonly id: string } | { readonly appId: string };
    interface User {
      readonly id: string;                       // usr_… (derivable, always synchronous)
      readonly appId: string | null;             // customer's user id (always synchronous)
      readonly anonymousId: string | null;
      /** True when the triggering request carried a valid Ket user token (01 §4.7) or came from an sk key / server path.
       *  False = the identity was only claimed by a public-key client and may be spoofed. */
      readonly verified: boolean;
      readonly createdAt: EpochMs;               // first seen by Ket (not the app's signup date; that is props.creation_date if the app sends it)
      readonly identifiedAt: EpochMs | null;
      readonly lastSeenAt: EpochMs;
      readonly props: Readonly<UserProps>;       // customer properties, verbatim keys ({} when propsLoaded is false)
      readonly propsLoaded: boolean;             // false when the profile was not ready within the prefetch wait (5 ms)
      readonly devices: ReadonlyArray<Device>;   // most recent 10
      /** The user's platforms, one per OS name, latest use first. Replaces the scalar OS of the profile (users.get `os`);
       *  loaded with the profile, [] when propsLoaded is false. */
      readonly os: ReadonlyArray<UserOs>;
      readonly kv: UserKV;
      inCohort(key: CohortKey): Promise<boolean>;
      eventCount(name: EventName, opts?: { sinceMs?: EpochMs }): Promise<number>;
      setProps(set: Partial<UserProps>, opts?: { once?: boolean }): Promise<void>;   // needs users:"write"
      unsetProps(keys: ReadonlyArray<string>): Promise<void>;
    }
    /** The user as seen inside a hook: adds prefetched counts, spending and the flag/offer state helpers (05 §10).
     *  All per-user data lives here, never on ctx itself (OD-04). */
    interface HookUser extends User {
      /** Event counts for the triggering event and every name in prefetch.eventCounts; other names are absent (use eventCount()). */
      readonly counts: Readonly<Record<string, number>>;
      /** This user's AI spending (04 §10.1), read from the user's shard counters with the snapshot; zeros when the user has none. */
      readonly spending: UsageWindows;
      readonly flags: UserFlags;
      readonly offers: UserOffers;
    }
    type KvVal<K extends string> = K extends keyof UserKvShape ? UserKvShape[K] : JsonValue;
    /** User Store (code name UserKV, OD-18): Ket-owned per-user KV. Writes are serialized at the user's shard owner; acked writes may be lost within a ≤50 ms flush window on node crash.
     *  Keys starting with "$" are reserved for Ket ($flags. $offer. $exp. $iam. $inbox) and throw KetError("invalid_input", {reason:"reserved_key"}).
     *  Every write carries an idempotency key (invocation.idempotencyKey + call sequence) so a replayed invocation's writes are no-ops:
     *  KV writes are effectively once per triggering event uuid (§6.3). */
    interface UserKV {
      get<K extends string>(key: K): Promise<KvVal<K> | undefined>;
      getMany<K extends string>(keys: ReadonlyArray<K>): Promise<{ [P in K]?: KvVal<P> }>;
      /** Updater form runs a CAS loop (≤5 tries, then KetError "conflict"). Returns the stored value. */
      set<K extends string>(key: K, value: KvVal<K> | ((old: KvVal<K> | undefined) => KvVal<K>), opts?: { ttlMs?: number }): Promise<KvVal<K>>;
      incr(key: string, by?: number): Promise<number>;
      delete(key: string): Promise<void>;
    }

    // ───────── Events ─────────
    interface KetEvent<N extends string = string> {
      readonly id: string; readonly name: N; readonly ts: EpochMs; readonly receivedAt: EpochMs;
      readonly props: Readonly<EventProps<N>>;
      readonly sessionId: string | null; readonly deviceId: string | null;
      readonly source: "sdk" | "api" | "script" | "import" | "webhook";
      readonly context: { readonly os?: string; readonly browser?: string; readonly deviceType?: string; readonly country?: string;
                          readonly url?: string; readonly appVersion?: string; readonly locale?: string };
    }
    interface EventContext<N extends string = string> extends BaseContext {
      readonly event: KetEvent<N>;
      readonly client: ClientSlug | null;
      /** Occurrences of this event by ctx.user including this one (0 when no user). Exact: the shard owner increments the
       *  counter and builds ctx with the post-increment value; duplicate event uuids do not re-increment or re-invoke (§6.3). */
      readonly userTriggerCount: number;
    }
    interface TriggerOptions<N extends string> { user?: UserRef | null; props?: EventProps<N>; data?: JsonObject; ts?: EpochMs }
    interface TransformContext extends BaseContext { readonly events: ReadonlyArray<KetEvent> }
    interface TransformResult { drop?: ReadonlyArray<string>; set?: { [eventId: string]: JsonObject } }
    interface EventsApi {
      event<N extends EventName>(name: N): { get trigger(): HookPoint<EventContext<N>>; set trigger(h: HookSlot<EventContext<N>>) };
      /** Batch transform before storage. */
      get transform(): HookPoint<TransformContext>; set transform(h: HookSlot<TransformContext, TransformResult | void>);
      /** Record a server-side event and run its hooks. Passing a ctx copies ctx.user and forwards ctx.toJSON() as data. */
      trigger<N extends EventName>(name: N, from?: BaseContext | TriggerOptions<N>): Promise<{ id: string }>;
    }

    interface UserLifecycleContext extends BaseContext { readonly user: HookUser }
    interface MergeContext extends BaseContext { readonly user: HookUser; readonly mergedFrom: { readonly id: string; readonly anonymousId: string | null } }
    interface UserDeletedContext extends BaseContext { readonly user: null; readonly deleted: { readonly id: string; readonly appId: string | null; readonly dsrId: string } }
    interface UsersApi {
      get created(): HookPoint<UserLifecycleContext>; set created(h: HookSlot<UserLifecycleContext>);
      get identified(): HookPoint<UserLifecycleContext>; set identified(h: HookSlot<UserLifecycleContext>);
      get merged(): HookPoint<MergeContext>; set merged(h: HookSlot<MergeContext>);
      get deleted(): HookPoint<UserDeletedContext>; set deleted(h: HookSlot<UserDeletedContext>);
      get(ref: UserRef): Promise<User | null>;
    }
    interface SessionContext extends BaseContext { readonly session: { readonly id: string; readonly startedAt: EpochMs; readonly endedAt: EpochMs; readonly events: number; readonly entryUrl: string | null } }
    interface SessionsApi { get ended(): HookPoint<SessionContext>; set ended(h: HookSlot<SessionContext>) }
    interface CohortContext extends BaseContext { readonly user: HookUser; readonly cohort: { readonly key: string; readonly id: string } }
    interface CohortsApi {
      cohort(key: CohortKey): {
        get entered(): HookPoint<CohortContext>; set entered(h: HookSlot<CohortContext>);
        get left(): HookPoint<CohortContext>; set left(h: HookSlot<CohortContext>);
      };
    }

    // ───────── Crash ─────────
    /** Field names follow the Sentry event schema (06 §2.2) so Sentry-SDK payloads map 1:1. */
    interface StackFrame { readonly function: string | null; readonly filename: string | null; readonly module: string | null; readonly lineno: number | null; readonly colno: number | null; readonly inApp: boolean }
    interface CrashException { readonly type: string; readonly value: string; readonly frames: ReadonlyArray<StackFrame> /* outermost last */ }
    interface CrashContext extends BaseContext {
      /** Slug of the client the crash came from (key-bound client wins; a pk cannot claim "server", 06 §2.11). */
      readonly client: ClientSlug | null;
      readonly crash: {
        readonly id: string; readonly ts: EpochMs; readonly release: string | null; readonly platform: PlatformKey;
        readonly level: "debug" | "info" | "warning" | "error" | "fatal"; readonly handled: boolean;
        readonly exceptions: ReadonlyArray<CrashException>;
        readonly tags: Readonly<Record<string, string>>; readonly fingerprint: ReadonlyArray<string>;
        readonly breadcrumbs: ReadonlyArray<{ readonly ts: EpochMs; readonly category: string; readonly message: string }>;
        /** Human-readable rendering (the `.txt` export's format), PII-scrubbed, ≤ 256 KiB. */
        readonly fullContent: string;
        readonly symbolicated: "none" | "ok" | "partial" | "missing" | "failed";
        readonly attachments: ReadonlyArray<{ readonly id: string; readonly name: string; readonly size: number; readonly contentType: string; read(): Promise<ArrayBuffer> }>;
      };
      readonly issue: { readonly id: string; readonly shortId: string /* "WEB-123" */; readonly title: string; readonly priority: Priority;
                        readonly status: "unresolved" | "resolved" | "ignored";
                        readonly isNew: boolean; readonly isRegression: boolean;
                        /** First occurrence of this issue in ctx.crash.release. */
                        readonly newInRelease: boolean;
                        readonly occurrences24h: number; readonly users24h: number /* approximate, shard counters */; readonly firstSeenAt: EpochMs };
      /** 1 = lowest, 5 = most urgent. Effect crash.set_priority. */
      setPriority(p: Priority): void;
      /** ≤ 10 tags per invocation. Effect crash.add_tags. */
      addTags(tags: Record<string, string>): void;
      /** mem_… or member email; unknown member → ignored + log line. Effect crash.assign. */
      assign(member: string): void;
      /** Mark the issue ignored. Effect crash.ignore. */
      ignore(opts?: { untilMs?: EpochMs }): void;
      /** Built-in alert rules skip this occurrence (the script alerts on its own). Effect crash.skip_alerts. */
      skipAlerts(): void;
    }
    type Priority = 1 | 2 | 3 | 4 | 5;
    interface BeforeGroupContext extends CrashContext { setFingerprint(parts: ReadonlyArray<string>): void }
    interface CrashApi {
      get report(): HookPoint<CrashContext>; set report(h: HookSlot<CrashContext>);
      get issueCreated(): HookPoint<CrashContext>; set issueCreated(h: HookSlot<CrashContext>);
      get regressed(): HookPoint<CrashContext>; set regressed(h: HookSlot<CrashContext>);
      get beforeGroup(): HookPoint<BeforeGroupContext>; set beforeGroup(h: HookSlot<BeforeGroupContext>);
    }

    // ───────── Feedback ─────────
    interface FeedbackContext extends BaseContext {
      readonly client: ClientSlug | null;
      readonly feedback: { readonly id: string; readonly text: string | null; readonly rating: number | null; readonly category: string | null;
                           readonly sentiment: { readonly value: string; readonly label: string; readonly score: number } | null;
                           readonly source: FeedbackSource; readonly url: string | null; readonly aiConversationId: string | null };
      readonly sentimentOptions: ReadonlyArray<{ readonly value: string; readonly label: string; readonly icon: string | null; readonly score: number }>;
      setCategory(c: string): void; addTags(tags: ReadonlyArray<string>): void; setSentiment(value: string): void;
    }
    interface SurveyContext extends BaseContext { readonly survey: { readonly id: string; readonly key: string }; readonly answers: Readonly<JsonObject> }
    interface FeedbackApi {
      get submitted(): HookPoint<FeedbackContext>; set submitted(h: HookSlot<FeedbackContext>);
      get surveyResponse(): HookPoint<SurveyContext>; set surveyResponse(h: HookSlot<SurveyContext>);
    }

    // ───────── KRM (26 §15.3): triggers fired after the change commits, never on ingest ─────────
    interface KrmMonitorView {
      readonly id: string; readonly name: string; readonly state: Monitor["state"]; readonly labels: Readonly<Record<string, string>>;
      readonly os: string | null; readonly arch: string | null; readonly hostname: string | null; readonly version: string | null;
      readonly lastSeenAt: EpochMs | null;
    }
    interface KrmStatusContext extends BaseContext {
      readonly monitor: KrmMonitorView; readonly state: Monitor["state"]; readonly previous: Monitor["state"]; readonly reason: string | null;
    }
    interface KrmCheckContext extends BaseContext {
      readonly monitor: KrmMonitorView;
      readonly check: { readonly name: string; readonly kind: string | null; readonly up: boolean; readonly previous: boolean | null; readonly message: string | null };
    }
    interface KrmConfigContext extends BaseContext {
      readonly monitor: KrmMonitorView; readonly version: number; readonly ok: boolean; readonly error: string | null;
    }
    interface KrmApi {
      get statusChanged(): HookPoint<KrmStatusContext>; set statusChanged(h: HookSlot<KrmStatusContext>);
      get checkChanged(): HookPoint<KrmCheckContext>; set checkChanged(h: HookSlot<KrmCheckContext>);
      get configApplied(): HookPoint<KrmConfigContext>; set configApplied(h: HookSlot<KrmConfigContext>);
    }

    // ───────── Railway (27 §18): utils.railway and the railway.* hook families ─────────
    interface RailwayServiceView {
      readonly id: string; readonly name: string | null; readonly project: string | null; readonly environment: string | null;
      readonly own: boolean;               // Ket's own service
    }
    interface RailwayReplicaContext extends BaseContext {
      readonly service: RailwayServiceView;
      readonly change: "appeared" | "status" | "retired" | "joined" | "left";
      readonly previous: RailwayReplicaStatus | null;
      readonly replica: Readonly<Omit<RailwayReplica, "status">> & { readonly status: RailwayReplicaStatus | null };
    }
    interface RailwayScaleContext extends BaseContext {
      readonly service: RailwayServiceView; readonly source: "manual" | "autoscale";
      readonly change: Readonly<RailwayScaleChange>;
    }
    interface RailwayHooksApi {
      /** Hook railway.deployChanged (logged on failure; the annotation and webhook events are written first). */
      get deployChanged(): HookPoint<RailwayDeployContext>; set deployChanged(h: HookSlot<RailwayDeployContext>);
      get replicasChanged(): HookPoint<RailwayReplicaContext>; set replicasChanged(h: HookSlot<RailwayReplicaContext>);
      get scaleApplied(): HookPoint<RailwayScaleContext>; set scaleApplied(h: HookSlot<RailwayScaleContext>);
    }

    // ───────── Cloudflare (28 §18): utils.cloudflare and the cloudflare.* hook families ─────────
    /** ctx of cloudflare.workerException: one uncaught exception of a worker, once, whichever path delivered it first. */
    interface CloudflareExceptionContext extends BaseContext {
      readonly worker: string | null; readonly version: string | null;     // the script name and version id
      readonly rayId: string | null;       // 16 hex digits, without the data center
      readonly exception: { readonly name: string; readonly message: string; readonly stack: string | null };
      readonly requestId: string | null;   // the linked Ket request (`req_…`), when its trace was kept
      readonly traceId: string | null; readonly spanId: string | null;
      /** otlp: a Worker trace or log; logpush: a Workers Trace Events row; tail: the Tail Worker. */
      readonly source: "otlp" | "logpush" | "tail"; readonly at: EpochMs;
    }
    /** ctx of cloudflare.deployChanged: a tracked worker has a new active deployment. */
    interface CloudflareDeployContext extends BaseContext {
      readonly worker: string; readonly accountId: string;
      /** The Cloudflare install (`int_…`) that saw it. */
      readonly integrationId: string;
      readonly deployment: {
        readonly id: string; readonly versionId: string | null; readonly previousVersionId: string | null;
        readonly versions: ReadonlyArray<{ readonly id: string; readonly percentage: number }>;   // more than one: a gradual rollout
        readonly message: string | null; readonly author: string | null; readonly trigger: string | null; readonly at: EpochMs;
      };
    }
    /** ctx of cloudflare.deliveryChanged: data from Cloudflare stopped, came back, or Cloudflare reports an error. */
    interface CloudflareDeliveryContext extends BaseContext {
      readonly kind: "destination" | "logpush_job"; readonly id: string; readonly name: string;
      readonly signal: "traces" | "logs" | null;   // of a destination
      readonly dataset: string | null;             // of a Logpush job
      /** export_removed: a deploy without the wrangler setting took the destination off its worker. */
      readonly change: "silent" | "failing" | "export_removed" | "recovered";
      readonly previous: string; readonly reason: string | null; readonly at: EpochMs;
    }
    interface CloudflareHooksApi {
      /** Hook cloudflare.workerException: open an issue, page someone, or skip a known error. */
      get workerException(): HookPoint<CloudflareExceptionContext>; set workerException(h: HookSlot<CloudflareExceptionContext>);
      /** Hook cloudflare.deployChanged: also fires for a rollback and for each step of a gradual rollout. */
      get deployChanged(): HookPoint<CloudflareDeployContext>; set deployChanged(h: HookSlot<CloudflareDeployContext>);
      /** Hook cloudflare.deliveryChanged: the place to tell someone that traces, logs or a Logpush job stopped arriving. */
      get deliveryChanged(): HookPoint<CloudflareDeliveryContext>; set deliveryChanged(h: HookSlot<CloudflareDeliveryContext>);
    }

    // ───────── AI ─────────
    interface AiContentPart { readonly type: "text" | "image" | "file" | "tool_use" | "tool_result"; readonly text?: string; readonly [k: string]: JsonValue | undefined }
    interface AiMessage { readonly role: "system" | "user" | "assistant" | "tool"; readonly content: string | ReadonlyArray<AiContentPart>; readonly name?: string }
    /** Superset across providers. Each target clamps to the levels its model supports (e.g. Anthropic: none/minimal → low). */
    type ReasoningEffort = "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";
    interface Usage { readonly tokens: number; readonly inputTokens: number; readonly outputTokens: number;
                      readonly cacheReadTokens: number; readonly cacheWriteTokens: number; readonly costMicros: number; readonly requests: number }
    type UsageWindows = { readonly [W in WindowUnit]: Usage }
    /** AI log level for one request (04 §12, OD-55): none = no row body, metadata = the admin default out of the box, full = bodies. */
    type AiLogMode = "none" | "metadata" | "full";
    interface Conversation {
      readonly id: string;                   // cnv_… (Ket id)
      readonly externalId: string;           // app-supplied conversation id (ket-conversation-id header / metadata)
      /** Messages in the conversation as of this request: the request's messages[] length for stateless APIs,
       *  the stored cumulative count for stateful ones (previous_response_id). */
      readonly length: number;
      readonly turns: number;                // proxied requests in this conversation, including this one
      /** Cumulative: up to the previous request in sync hooks that run before routing, including this request in
       *  ai.onResponse and every .background variant (04 §9.3). */
      readonly usage: Usage;
      readonly model: ModelRef | null;       // current sticky override (null = none)
      readonly reasoningEffort: ReasoningEffort | null;   // current sticky override
      readonly startedAt: EpochMs; readonly lastMessageAt: EpochMs;
      /** How the proxy recognised it: an explicit id (session_id, x-session-id, ket-conversation-id), a cache key
       *  (ket-cache-key, prompt_cache_key) or its opening messages (history). */
      readonly identifiedBy: "explicit" | "cache_key" | "history";
      /** false when "Store conversations" is off (env, key or ket-store-conversation): no row or history is kept;
       *  the state lives in proxy memory for 30 idle minutes (shared by every node), so overrides last that long,
       *  and ai.conversation.ended never fires (04 §9). */
      readonly stored: boolean;
      messages(opts?: { last?: number }): Promise<AiMessage[]>;   // only if body logging is on
      /** Sticky override. From a sync hook that runs before routing (newMessage, started, initialPickModel) it also applies to this
       *  request; from any other hook it applies from the next request. Effect ai.conversation.set_model; changes prompt-cache key (provider+model). */
      setModel(m: ModelRef | ModelAlias): void;
      /** Owner's spelling kept. Effect ai.conversation.set_model_reasoning_effort. */
      setModelReasoningEffort(e: ReasoningEffort | null): void;
      /** Effect ai.conversation.set_metadata. */
      setMetadata(key: string, value: string): void;
      /** Drop model + effort overrides. Effect ai.conversation.clear_overrides. */
      clearOverrides(): void;
    }
    interface AiRequest {
      readonly id: string;                              // air_…
      readonly api: AiClientFormat;
      readonly kind: AiModelKind;                       // "chat" unless the request hit a non-chat endpoint (04 §24)
      readonly rawModel: string;                        // as sent by the app
      readonly messages: ReadonlyArray<AiMessage>;      // [] unless hook({needs:["messages"]}); then last 20 / 64 KB; full via conversation.messages()
      readonly lastUserMessage: string | null;          // truncated to 4 KB; default smartDecide input. For non-chat kinds: the prompt, input text or query
      readonly params: { readonly temperature?: number; readonly maxTokens?: number; readonly reasoningEffort?: ReasoningEffort; readonly tools: number; readonly stream: boolean };
      readonly hasImages: boolean;
      readonly metadata: Readonly<Record<string, string>>;
      readonly estimatedInputTokens: number;
    }
    interface AiRequestContext extends BaseContext {
      readonly request: AiRequest;
      /** The requested model resolved to an alias, or null if the app named a raw provider model. */
      readonly requestedModel: ModelRef | null;
      readonly conversation: Conversation | null;   // null when the request carries no conversation id
      /** Spending of the whole environment (OD-04). This user's spending is ctx.user.spending; key and alias spend come from Op ai.spend.query. */
      readonly spending: UsageWindows;
      readonly virtualKey: { readonly id: string; readonly name: string } | null;
      /** Effect ai.set_params. Params a target does not support are dropped and reported (04 §5.3). */
      setParams(p: { temperature?: number; maxTokens?: number; reasoningEffort?: ReasoningEffort }): void;
      /** Request tag (ai_requests.tags). Effect ai.tag. */
      tag(key: string, value: string): void;
      /** Log level for this request, over the admin-set env default (OD-55). Effect ai.set_log_mode. End-user opt-out still wins (04 §12.1). */
      logMode(mode: AiLogMode): void;
      /** What happens when the app's client disconnects mid-stream: "cancel" (default) or "drain" (OD-61, 04 §3.6). Effect ai.set_abort_behavior. */
      setAbortBehavior(b: "cancel" | "drain"): void;
      /** Targets of the requested model or alias, with provider data (R-35, 16 §13.6; planned, #318). */
      readonly targets: RankedList<TargetRef>;
      /** Pareto fronts and blends over benchmark data (R-35; planned, #318). */
      readonly benchmarks: BenchmarksApi;
    }
    interface BeforeSendContext extends AiRequestContext {
      readonly model: ModelRef;                         // chosen so far
      setMessages(m: ReadonlyArray<AiMessage>): void;   // effect ai.set_messages
      addFallback(m: ModelRef | ModelAlias): void;      // effect ai.add_fallback
      block(opts: { status?: 400 | 403 | 429; message: string }): void;   // effect ai.block
    }
    interface AiErrorContext extends AiRequestContext { readonly model: ModelRef; readonly error: { readonly status: number; readonly code: string; readonly provider: string; readonly apiType: AiApiType; readonly attempt: number } }
    interface AiResponseContext extends AiRequestContext {
      readonly model: ModelRef;
      readonly response: { readonly status: number; readonly finishReason: string | null; readonly usage: Usage; readonly latencyMs: number; readonly ttftMs: number | null;
                           readonly cacheHit: boolean; text(): Promise<string | null> /* null when body logging off */;
                           /** message transforms that changed the prompt (04 §25.3), e.g. ["middle-out"] */
                           readonly transformsApplied: ReadonlyArray<string> };
    }
    interface ConversationContext extends AiRequestContext { readonly conversation: Conversation }
    /** ai.onRequest.resolveAlias (04 §7.3b, R-27): the AI request plus the alias of the "$$ket:alias=<alias>" placeholder stage 4b resolves. */
    interface ResolveAliasContext extends AiRequestContext { readonly alias: ModelAlias }
    /** A satisfaction estimate was written (04 §13.3): `score` is P(positive), `signals` the model inputs present. */
    interface SatisfactionContext extends BaseContext {
      readonly conversationId: string; readonly messageId: string; readonly score: number; readonly signals: Readonly<JsonObject>;
      readonly stage: "final" | "updated"; readonly predictedValue: string | null; readonly predictedRating: number;
      readonly confidence: number; readonly modelVersion: string; readonly topFactors: Readonly<Record<string, number>>;
      /** The user's own feedback as a 0..1 score, once given. */
      readonly explicitScore: number | null;
    }
    interface BudgetContext extends BaseContext { readonly budget: { readonly scope: "user" | "env" | "virtual_key"; readonly limitMicros: number; readonly spentMicros: number; readonly window: WindowUnit } }
    /** undefined keeps ctx.requestedModel; an array is a fallback chain tried in order (04 §7.7). */
    type ModelPick = ModelRef | ModelAlias | ReadonlyArray<ModelRef | ModelAlias>
      /** disableFallbacks (R-35, 16 §14; planned, #320): true = only the picked target(s), no retry on other targets; the request fails if they fail. */
      | { model: ModelRef | ModelAlias; disableFallbacks?: boolean } | { chain: ReadonlyArray<ModelRef | ModelAlias>; disableFallbacks?: boolean } | undefined;
    /** Response cache of utils.fetch (R-35, 16 §15). mode "ttl" (default when ttlMs is set) keeps the response ttlMs; mode "http" follows Cache-Control, Expires, ETag/Last-Modified revalidation, Vary and Age, capped by maxTtlMs. Every lifetime is capped at 7 days. */
    interface FetchCacheOptions {
      mode?: "ttl" | "http"; ttlMs?: number; maxTtlMs?: number;
      /** Explicit cache key; required to cache a POST. Default key: method + final URL + the vary request headers. */
      key?: string;
      /** Request header names that are part of the key (in "http" mode the response Vary header adds more). */
      vary?: ReadonlyArray<string>;
      staleWhileRevalidateMs?: number; staleIfErrorMs?: number;
      /** Share the entry with every script of the project in this env (default: this script only). */
      shared?: boolean;
      /** Cache even when the response says no-store or private. */
      force?: boolean;
    }
    /** A raw ModelRef ("raw:<provider>/<model>"), another alias's ModelRef or placeholder (at most 3 hops, then alias_loop), or
     *  undefined: the alias table and the env routing rules resolve the alias. */
    type AliasResolution = ModelRef | string | undefined;
    /** ai.eval.score (04 §15.3): a `script` evaluator scoring an eval run item (runId, itemId) or a sampled live request (onlineEvalId, requestId). */
    interface EvalScoreContext extends BaseContext {
      readonly evaluator: { readonly id: string; readonly slug: string; readonly name: string; readonly config: Readonly<JsonObject> };
      readonly input: { readonly messages?: ReadonlyArray<AiMessage>; readonly variables?: Readonly<JsonObject> };
      readonly inputText: string; readonly output: string; readonly expected: string | null; readonly metadata: Readonly<JsonObject>;
      readonly runId: string | null; readonly onlineEvalId: string | null; readonly itemId: string | null; readonly requestId: string | null; readonly subject: string | null;
    }
    /** A score in 0..1 (passed when ≥ 0.5), a pass/fail boolean, or both with a reason; undefined leaves the item unscored. */
    type EvalScore = number | boolean | { score?: number; passed?: boolean; reason?: string };
    /** A dataset item in Ket's import format (04 §15.3): `input` is one user message, `messages` a whole exchange; prompt `variables`, the `expected` output and free `metadata`. */
    interface DatasetEntry {
      /** The source item's `dsi_…` id (sent to the hook; ignored in what it returns). */
      readonly id?: string;
      readonly input?: string; readonly messages?: ReadonlyArray<AiMessage>; readonly variables?: Readonly<JsonObject>;
      readonly expected?: string | null; readonly metadata?: Readonly<JsonObject>;
    }
    /** dataset.preprocess (04 §15.3): a batch (1–200) of a dataset's entries, from the preprocess dry run or apply of the dataset page or Op ai_eval_datasets.preprocess. */
    interface DatasetPreprocessContext extends BaseContext {
      readonly dataset: { readonly id: string; readonly slug: string; readonly name: string };
      readonly entries: ReadonlyArray<DatasetEntry>;
      /** `dryRun`: the entries come from the dry run's sample and nothing is written. */
      readonly batch: { readonly index: number; readonly size: number; readonly dryRun: boolean };
      /** The `args` the preprocess was started with ({} when none). */
      readonly args: Readonly<JsonObject>;
    }
    /** Model kinds the proxy serves (04 §24.1). */
    type AiModelKind = "chat" | "embedding" | "rerank" | "image" | "video" | "tts" | "stt" | "decision";
    /** The client-facing request shape a request arrived in (04 §2.1, §24). */
    type AiClientFormat = "openai.chat" | "openai.responses" | "anthropic.messages" | "gemini.generate" | "openai.embeddings" | "openai.images"
                        | "openai.speech" | "openai.transcriptions" | "ket.rerank" | "ket.videos" | "ket.decisions";
    // ── custom apiType conversion (04 §4.4): the provider's attached script converts both directions ──
    type AiProviderOperation = "chat" | "embeddings" | "rerank" | "images" | "speech" | "transcription" | "decisions" | "video.submit" | "video.poll" | "video.content";
    /** Body of a conversion: JSON, UTF-8 text, or base64 bytes (inline payloads are capped at 1 MB per call). */
    type AiPayload = JsonValue | { readonly base64: string; readonly contentType: string };
    /** Units for accounting. Omit what the provider does not report; Ket estimates the rest and marks the row usage_estimated (04 §24.1). */
    interface AiUsageReport {
      inputTokens?: number; outputTokens?: number; cacheReadTokens?: number; cacheWriteTokens?: number; reasoningTokens?: number;
      images?: number; audioSecondsIn?: number; audioSecondsOut?: number; videoSeconds?: number; inputChars?: number; searchUnits?: number;
      /** Upstream-reported price in micro-USD; wins over catalog prices. */
      costMicros?: number;
    }
    interface AiUpstreamRequest {
      method?: "GET" | "POST" | "DELETE";
      /** Absolute, or a path relative to the provider's baseUrl (default: baseUrl). */
      url?: string;
      /** Values may contain "{{apiKey}}", substituted after the hook so the key never enters the isolate. */
      headers?: Record<string, string>;
      body?: AiPayload;
    }
    interface AiClientResponse { status?: number; headers?: Record<string, string>; body: AiPayload; usage?: AiUsageReport }
    interface AiStreamEvent { readonly event?: string | null; readonly data?: string; readonly base64?: string }
    interface AiStreamResult {
      emit: ReadonlyArray<{ event?: string; data?: string; base64?: string }>; state?: JsonValue; usage?: AiUsageReport;
      /** The upstream failed mid-stream (emit already holds the client's error event): Ket ends the stream and records it as failed. */
      error?: { code?: string; message?: string };
    }
    interface AiErrorVerdict { action: "retry" | "fallback" | "fatal"; code?: string; retryAfterMs?: number; message?: string }
    interface AiProviderContext extends BaseContext {
      readonly provider: { readonly id: string; readonly slug: string; readonly baseUrl: string; readonly settings: Readonly<JsonObject> };
      readonly operation: AiProviderOperation;
      readonly clientFormat: AiClientFormat;
      readonly model: { readonly kind: AiModelKind; readonly upstreamModel: string };
      /** The client's original request in clientFormat; nothing is translated first. */
      readonly request: { readonly body: AiPayload; readonly stream: boolean; readonly headers: Readonly<Record<string, string>> };
    }
    interface AiUpstreamResponse { readonly status: number; readonly headers: Readonly<Record<string, string>>; readonly body: AiPayload }
    interface AiProviderResponseContext extends AiProviderContext { readonly upstream: AiUpstreamResponse }
    interface AiProviderStreamContext extends AiProviderContext {
      readonly events: ReadonlyArray<AiStreamEvent>;     // coalesced batch of upstream events (04 §4.4)
      readonly state: JsonValue;                         // what the previous call returned; null on the first call; <= 4 KB
      readonly final: boolean;                           // true on the last call, after upstream ended
    }
    /** Hooks of one custom provider (ai.provider(slug)). convertRequest, convertResponse and, when the provider streams, convertStream are
     *  required; convertError is optional. Sync only: a .background registration is a deploy error. Fail closed: errors → 502 provider_script_failed. */
    interface AiProviderHooks {
      get convertRequest(): HookPoint<AiProviderContext>; set convertRequest(h: HookSlot<AiProviderContext, AiUpstreamRequest>);
      get convertResponse(): HookPoint<AiProviderResponseContext>; set convertResponse(h: HookSlot<AiProviderResponseContext, AiClientResponse>);
      get convertStream(): HookPoint<AiProviderStreamContext>; set convertStream(h: HookSlot<AiProviderStreamContext, AiStreamResult>);
      get convertError(): HookPoint<AiProviderResponseContext>; set convertError(h: HookSlot<AiProviderResponseContext, AiErrorVerdict>);
    }
    interface AiPromptResult {
      readonly type: "managed" | "basic"; readonly version: number; readonly versionId: string;
      /** A basic prompt's text; null for a managed one. */
      readonly content: string | null;
      /** A managed prompt's model (alias or provider/model); null for a basic one. */
      readonly model: string | null;
      readonly messages: ReadonlyArray<AiMessage>;
    }
    interface AiApi {
      /** Conversion hooks of the custom provider with this slug (04 §4.4). Ids: ai.provider.convertRequest:<slug>, … */
      provider(slug: string): AiProviderHooks;
      onRequest: {
        get initialPickModel(): HookPoint<AiRequestContext>; set initialPickModel(h: HookSlot<AiRequestContext, ModelPick>);
        /** Stage 4b: resolves a "$$ket:alias=<alias>" placeholder at use time (sync, 20 ms / 200 ms, fail-open, no effects, cacheable with deps). */
        get resolveAlias(): HookPoint<ResolveAliasContext>; set resolveAlias(h: HookSlot<ResolveAliasContext, AliasResolution>);
        get beforeSend(): HookPoint<BeforeSendContext>; set beforeSend(h: HookSlot<BeforeSendContext>);
        get onError(): HookPoint<AiErrorContext>; set onError(h: HookSlot<AiErrorContext, ModelPick>);
      };
      get onResponse(): HookPoint<AiResponseContext>; set onResponse(h: HookSlot<AiResponseContext>);
      conversation: {
        get newMessage(): HookPoint<ConversationContext>; set newMessage(h: HookSlot<ConversationContext>);
        get started(): HookPoint<ConversationContext>; set started(h: HookSlot<ConversationContext>);
        get ended(): HookPoint<ConversationContext>; set ended(h: HookSlot<ConversationContext>);
      };
      get satisfactionEstimated(): HookPoint<SatisfactionContext>; set satisfactionEstimated(h: HookSlot<SatisfactionContext>);
      get budgetExceeded(): HookPoint<BudgetContext>; set budgetExceeded(h: HookSlot<BudgetContext>);
      eval: { get score(): HookPoint<EvalScoreContext>; set score(h: HookSlot<EvalScoreContext, EvalScore | undefined>) }; // ai.eval.score: scores for evaluators of kind script
      /** Return the batch transformed: map, filter (fewer entries) or split (more); undefined keeps it. Errors stop the preprocess. */
      dataset: { get preprocess(): HookPoint<DatasetPreprocessContext>; set preprocess(h: HookSlot<DatasetPreprocessContext, DatasetEntry[] | undefined>) }; // ai.dataset.preprocess: rewrites or drops entries of an eval dataset
      /** The env's models with benchmark data, outside AI request hooks; needs ai: ["decide"] (R-35, 16 §13.6; planned, #318). */
      models(): ModelRegistry;
      /** AI prompts of the project (04 §15.1); needs ai: ["prompts"]. Works whatever the AI request templating setting. */
      prompts: {
        /** The version a label points at in this env (default "production"), or version `version`. A basic prompt gives its
         *  text in `content` (insert it into a system prompt yourself); a managed one its rendered `messages` (with `variables`) and `model`.
         *  Throws KetError("not_found") for an unknown prompt or label. */
        get(slug: string, opts?: { label?: string; version?: number; variables?: JsonObject }): Promise<AiPromptResult>;
      };
      /** Call a model alias through the Ket proxy (logged, counted in spending). Unsupported params are dropped. */
      complete(req: { model: ModelRef | ModelAlias; messages: ReadonlyArray<AiMessage>; maxTokens?: number; temperature?: number; reasoningEffort?: ReasoningEffort; timeoutMs?: number }): Promise<{ text: string; usage: Usage }>;
    }

    // ───────── Flags ─────────
    type FlagVal<K extends string> = K extends keyof FlagMap ? FlagMap[K] : FlagValue;
    type FlagKey = Open<Extract<keyof FlagMap, string>>;
    /** Same shape as the SDK/OFREP result (05 §4.4). */
    interface FlagResult<T = FlagValue> {
      readonly key: string; readonly value: T; readonly variant: string;
      readonly reason: "TARGETING_MATCH" | "SPLIT" | "DEFAULT" | "DISABLED" | "UNVERIFIED" | "ERROR";
      readonly reasonDetail?: "PREREQUISITE_FAILED" | "OVERRIDE" | "TARGET" | "HOOK";
      readonly ruleId?: string; readonly flagVersion: number;
    }
    interface FlagContext<K extends string = string> extends BaseContext {
      readonly flag: { readonly key: K; readonly variants: ReadonlyArray<{ readonly key: string; readonly value: FlagVal<K> }> };
      /** What the rules decided before this hook. */
      readonly result: FlagResult<FlagVal<K>>;
      /** Evaluation context sent with the request (merged over the profile). */
      readonly props: Readonly<JsonObject>;
      readonly client: ClientSlug | null;
    }
    /** ctx.user.flags: per-user overrides stored in the reserved "$flags." KV namespace (bridge op flags.override). */
    interface UserFlags {
      /** The stored override; source names who set it (member:mem_…, api:key_…, script:scv_…). */
      get(key: FlagKey): Promise<{ readonly variant: string; readonly expiresAt: EpochMs | null; readonly source?: string; readonly setAt?: EpochMs } | null>;
      /**
       * Stores a per-user override (Op flags.set_user_override, audited as this script). It is stored either way,
       * but evaluation serves it only while, in this environment:
       * - the flag has `allow_user_overrides` on (off by default; it makes the flag server-evaluated), and
       * - the flag is enabled (a disabled flag serves its off value before overrides are read).
       * Otherwise the invocation log gets a `warn` line saying why, and the build/deploy warn for a literal key.
       */
      set(key: FlagKey, variant: string, opts?: { ttlMs?: number }): Promise<void>;
      clear(key: FlagKey): Promise<void>;
      evaluate<K extends FlagKey>(key: K): Promise<FlagResult<FlagVal<K>>>;
    }
    /** ctx.user.offers: validated grants in the reserved "$offer." namespace (bridge ops offers.grant / offers.revoke). */
    interface UserOffers {
      active(): Promise<Array<{ readonly key: string; readonly value: number | JsonObject; readonly grantedAt: EpochMs; readonly expiresAt: EpochMs | null }>>;
      grant(key: string, opts: { value: number | JsonObject; ttlMs?: number; replace?: boolean }): Promise<"granted" | "exists" | "ineligible">;
      revoke(key: string): Promise<void>;
    }
    interface FlagHandle<K extends string> {
      /** Hook flags.evaluate:<key>: return a variant key to override, undefined to keep ctx.result. */
      get evaluate(): HookPoint<FlagContext<K>>; set evaluate(h: HookSlot<FlagContext<K>, string | undefined>);
      /** Env-level change (needs flags:"write" and allow_script_control on the flag); audited as the script actor;
       *  production may require approval. Bridge op flags.set_state. */
      setState(patch: { enabled?: boolean; rollout?: { ruleId?: string; percent: number }; comment: string }): Promise<void>;
      /** The incremental rollout plan of one rule (rule id, default "$default" = default_serve; 05 §5.1). Writes need
       *  flags:"write", are audited as the script actor and are not allowed from request-path hooks. */
      rollout(ruleId?: string): RolloutHandle;
      /** Schedules a change of this flag's env state at `at` (ISO time; 05 §5.3; bridge op flags.schedule_change);
       *  checked now and again when it applies. Needs flags:"write"; not from request-path hooks. */
      schedule(patch: FlagStatePatch, opts: { at: string; comment?: string; dryRun?: boolean }): Promise<ScheduledChange>;
      /** This flag's scheduled changes (bridge op flags.list_scheduled_changes). */
      scheduledChanges(opts?: { status?: ScheduledChange["status"]; limit?: number; after?: string }): Promise<{ scheduled_changes: ScheduledChange[]; next: string | null }>;
    }
    /** What flags.update sets, plus enabled (snake_case as the Op takes it). */
    interface FlagStatePatch {
      enabled?: boolean;
      off_variant?: string;
      default_serve?: JsonObject;
      rules?: JsonObject[];
      targets?: JsonObject;
      prerequisites?: Array<{ flag: string; variants: string[] }>;
      bucket_by?: string;
      track_exposures?: boolean;
      hook_enabled?: boolean;
      allow_user_overrides?: boolean;
      allow_script_control?: boolean;
    }
    /** Output of the scheduled change ops. */
    interface ScheduledChange {
      readonly id: string;
      readonly key: string;
      readonly env_id: string;
      readonly run_at: string;
      readonly patch: Readonly<FlagStatePatch>;
      readonly status: "pending" | "applied" | "failed" | "cancelled";
      readonly comment: string | null;
      readonly created_by: string;
      readonly applied_at: string | null;
      readonly applied_version: number | null;
      readonly error: string | null;
      readonly cancelled_by: string | null;
    }
    interface ScheduledChangeHandle {
      get(): Promise<ScheduledChange>;
      update(o: { at?: string; patch?: FlagStatePatch; comment?: string }): Promise<ScheduledChange>;
      cancel(comment?: string): Promise<ScheduledChange>;
    }
    /** One guard's evidence from the last check (05 §5.2). */
    interface GuardResult {
      readonly metric: string;
      readonly action: "pause" | "rollback";
      readonly breached: boolean;
      readonly reason?: "relative_increase" | "relative_decrease" | "absolute" | null;
      readonly treatment?: { readonly n: number; readonly mean: number | null };
      readonly control?: { readonly n: number; readonly mean: number | null };
      readonly checks: ReadonlyArray<{ readonly test: string; readonly threshold: number; readonly breached: boolean; readonly lift?: number; readonly bound?: number; readonly value?: number | null; readonly error?: string | null }>;
      readonly error?: string;
    }
    /** 0..100000 (1 = 0.001 %). */
    type RolloutBp = number;
    type RolloutStep = { rollout: RolloutBp; at?: string; after_ms?: number };
    type BusinessHours = { tz: string; days: Array<1 | 2 | 3 | 4 | 5 | 6 | 7>; from: string; to: string };
    /** Stored JSON shape (snake_case), as flags.set_rollout_plan takes it. */
    type RolloutPlanSpec =
      | { mode: "steps"; steps: RolloutStep[]; business_hours?: BusinessHours; split?: Array<[string, number]> }
      | { mode: "linear"; from: RolloutBp; to: RolloutBp; step: number; every_ms: number; start_at?: string; business_hours?: BusinessHours; split?: Array<[string, number]> };
    type RolloutGuard = { metric: string; action: "pause" | "rollback"; max_relative_increase?: number; max_relative_decrease?: number; max_absolute?: number; min_units?: number; event?: string };
    /** Output of flags.get_rollout_plan. */
    interface RolloutPlan {
      readonly id: string;
      readonly key: string;
      readonly rule_id: string;
      readonly plan: RolloutPlanSpec;
      readonly guards: readonly RolloutGuard[];
      readonly status: "active" | "paused" | "halted" | "completed" | "cancelled";
      readonly current_step: number;
      readonly next_at: string | null;
      readonly stepped_at: string | null;
      readonly applied_rollout: RolloutBp | null;
      readonly halt_reason: Readonly<JsonObject> | null;
      readonly started_at: string | null;
      readonly guards_checked_at: string | null;
      readonly guard_results: readonly GuardResult[] | null;
      readonly schedule: ReadonlyArray<{ step: number; rollout: RolloutBp; applied: boolean; due_at: string | null }>;
    }
    interface RolloutHandle {
      get(): Promise<RolloutPlan>;
      /** Replaces the rule's plan; a first step due now is applied at once. dryRun: validate only. */
      set(plan: RolloutPlanSpec, opts?: { guards?: RolloutGuard[]; dryRun?: boolean }): Promise<RolloutPlan>;
      pause(comment?: string): Promise<RolloutPlan>;
      resume(comment?: string): Promise<RolloutPlan>;
      cancel(comment?: string): Promise<RolloutPlan>;
      /** Apply the next step now. */
      advance(comment?: string): Promise<RolloutPlan>;
      /** Run the guards now (bridge op flags.check_rollout_guards); a breach halts the plan unless dryRun. */
      checkGuards(opts?: { dryRun?: boolean }): Promise<{ plan: RolloutPlan; results: GuardResult[]; halted: "pause" | "rollback" | null }>;
    }
    interface FlagsApi {
      flag<K extends FlagKey>(key: K): FlagHandle<K>;
      /** Value read (server-side evaluation for a user). */
      get<K extends FlagKey>(key: K, user?: UserRef): Promise<FlagVal<K>>;
      /**
       * Per-user override by variant key (null clears). Read by every evaluation path, including SDK local eval
       * bootstrap. Served only while the flag has `allow_user_overrides` on in this environment (default off) and is
       * enabled (disabled wins over an override); otherwise it is stored but ignored, and the invocation log says so.
       */
      override<K extends FlagKey>(user: UserRef, key: K, variant: string | null, opts?: { ttlMs?: number }): Promise<void>;
      /** The environment's rollout plans (bridge op flags.list_rollout_plans), paged with limit/after. */
      rolloutPlans(opts?: { key?: FlagKey; status?: RolloutPlan["status"]; limit?: number; after?: string }): Promise<{ plans: RolloutPlan[]; next: string | null }>;
      /** The environment's scheduled flag changes by run_at (bridge op flags.list_scheduled_changes). */
      scheduledChanges(opts?: { key?: FlagKey; status?: ScheduledChange["status"]; limit?: number; after?: string }): Promise<{ scheduled_changes: ScheduledChange[]; next: string | null }>;
      /** One scheduled change by `fsc_` id. */
      scheduledChange(id: string): ScheduledChangeHandle;
    }

    // ───────── Journeys & messaging (05 §11) ─────────
    /** A custom journey node type (05 §11.1.1, R-28): shown in the builder palette; settings form from `input`, one branch per output port. */
    interface JourneyNodeDef {
      name: string;
      description?: string;
      /** Icon name from the dashboard icon set. */
      icon?: string;
      /** JSON Schema of the settings; each field is a literal or a Liquid binding over the template variable namespace (05 §11.5.2). */
      input?: JsonObject;
      /** Named output ports (1..20, default ["next"]); "error" receives failures when declared. */
      outputs?: ReadonlyArray<string>;
      /** JSON Schema of `data` (≤ 4 KB), readable downstream as nodes.<nodeId>.output. */
      output?: JsonObject;
      /** "sync": in the step job, deadline default 5 s / max 30 s, no retries. "durable" (default): own job, timeout 30 s / 15 min, retried with backoff. */
      execution?: "sync" | "durable";
      timeoutMs?: number;
      /** durable only, 1..20, default 3 */
      maxAttempts?: number;
    }
    interface JourneyNodeContext extends BaseContext {
      readonly user: HookUser;
      readonly journey: { readonly key: string; readonly version: number; readonly node: string; readonly enrollmentId: string };
      /** The node's settings with bindings resolved, validated against `input`. */
      readonly input: Readonly<JsonObject>;
      readonly vars: Readonly<JsonObject>;
      /** Outputs (and errors) of earlier custom nodes in this enrollment. */
      readonly nodes: Readonly<Record<string, { readonly output?: Readonly<JsonObject>; readonly error?: { readonly code: string; readonly message: string } }>>;
      /** True in journeys.test runs (sends go only to the member's own address). */
      readonly testMode: boolean;
      setVar(key: string, value: JsonValue): void;   // effect journeys.set_var
    }
    interface JourneyNodeResult { port: string; data?: JsonObject }
    interface JourneysApi {
      /** Hook id journeys.node:<slug>; always awaited by the enrollment, no `.background` variant. */
      node(slug: string, def: JourneyNodeDef): { get run(): HookPoint<JourneyNodeContext>; set run(h: HookSlot<JourneyNodeContext, JourneyNodeResult>) };
      enroll(journeyKey: string, user: UserRef, vars?: JsonObject): Promise<"enrolled" | "already_enrolled" | "ineligible">;
    }
    /** v1 channels (R-28); push and SMS join when they ship. */
    type MessageChannel = Open<"email" | "in_app" | "webhook" | "slack" | "discord">;
    interface MessageBeforeSendContext extends BaseContext {
      readonly user: HookUser;
      readonly channel: MessageChannel;
      readonly template: { readonly key: string; readonly version: number };
      readonly vars: Readonly<JsonObject>;
      cancel(reason: string): void;              // effect messaging.cancel
      setVar(key: string, value: JsonValue): void;   // effect messaging.set_var
    }
    /** An email provider implemented by a script (05 §11.4.1, R-28). */
    interface MessagingProviderDef {
      label: string;
      /** JSON Schema of the channel connection's config; `format: "ket-secret"` fields hold a project secret name and reach the script as a secrets.ref URL. */
      configSchema?: JsonObject;
    }
    interface ProviderConnection { readonly id: string; readonly name: string; readonly config: Readonly<JsonObject> }
    interface EmailAddress { readonly email: string; readonly name?: string }
    interface ProviderSendContext extends BaseContext {
      readonly user: HookUser;
      readonly connection: ProviderConnection;
      readonly message: {
        readonly deliveryId: string; readonly to: EmailAddress; readonly from: EmailAddress; readonly replyTo: EmailAddress | null;
        readonly subject: string; readonly html: string | null; readonly text: string | null;
        readonly headers: Readonly<Record<string, string>>;
        readonly category: "marketing" | "transactional" | "operational"; readonly topic: string | null; readonly tags: ReadonlyArray<string>;
      };
    }
    type ProviderSendResult =
      | { status: "sent"; providerMessageId?: string; costMicros?: number }
      | { status: "rejected"; reason: string; suppress?: "hard_bounce" | "invalid" }
      | { status: "retry"; retryAfterMs?: number; reason?: string };
    interface ProviderCallbackContext extends BaseContext {
      readonly connection: ProviderConnection;
      readonly request: { readonly method: string; readonly headers: Readonly<Record<string, string>>; readonly query: Readonly<Record<string, string>>; readonly body: string };
    }
    interface ProviderCallbackResult {
      events: ReadonlyArray<{ providerMessageId: string; status: "delivered" | "bounced" | "complained" | "opened" | "clicked" | "unsubscribed"; ts?: EpochMs; bounce?: "hard" | "soft" }>;
      response?: { status: number; body?: string };
    }
    interface MessagingProviderHooks {
      /** Hook id messaging.provider.send:<slug> (required). No `.background` variant. */
      get send(): HookPoint<ProviderSendContext>; set send(h: HookSlot<ProviderSendContext, ProviderSendResult>);
      /** Hook id messaging.provider.callback:<slug> (optional). No `.background` variant. */
      get callback(): HookPoint<ProviderCallbackContext>; set callback(h: HookSlot<ProviderCallbackContext, ProviderCallbackResult>);
    }
    interface MessagingApi {
      get beforeSend(): HookPoint<MessageBeforeSendContext>; set beforeSend(h: HookSlot<MessageBeforeSendContext>);
      /** Registers a script email provider `script:<slug>` (05 §11.4.1); assign `.send` (required) and `.callback`. */
      provider(slug: string, def: MessagingProviderDef): MessagingProviderHooks;
      /** Transactional send of one template to one user (bridge op messages.send, 05 §11.3.1). Needs the `messaging` capability.
       *  The template must be transactional or operational. idempotencyKey defaults to the invocation's key plus the call sequence. */
      send(req: { template: string; user: UserRef; channel?: MessageChannel; vars?: JsonObject; event?: { name: string; props?: JsonObject }; locale?: string; idempotencyKey?: string }):
        Promise<{ deliveryId: string; status: "queued" | "suppressed" | "deferred"; reason?: string; replayed: boolean }>;
    }

    // ───────── Schedules, jobs, computed, http, webhooks ─────────
    interface ScheduleContext extends BaseContext { readonly user: null; readonly schedule: { readonly name: string; readonly cron: string; readonly scheduledAt: EpochMs } }
    interface SchedulesApi { cron(name: string, expr: string, opts?: { timezone?: string }): { get run(): HookPoint<ScheduleContext>; set run(h: HookSlot<ScheduleContext>) } }
    interface JobContext<A extends JsonObject = JsonObject> extends BaseContext { readonly job: { readonly id: string; readonly name: string; readonly args: Readonly<A>; readonly enqueuedAt: EpochMs } }
    interface JobsApi {
      job<A extends JsonObject = JsonObject>(name: string): { get run(): HookPoint<JobContext<A>>; set run(h: HookSlot<JobContext<A>>) };
      enqueue(name: string, args?: JsonObject, opts?: { delayMs?: number; runAt?: EpochMs; uniqueKey?: string; maxAttempts?: number; user?: UserRef }): Promise<{ id: string }>;
    }
    type CompVal<K extends string> = K extends keyof ComputedMap ? ComputedMap[K] : JsonValue;
    interface ComputeContext<K extends string = string> extends BaseContext { readonly key: K; readonly params: Readonly<Record<string, string>> }
    interface ComputedApi {
      set<K extends string>(key: K, value: CompVal<K>, opts?: { user?: UserRef; ttlMs?: number; public?: boolean }): Promise<void>;
      get<K extends string>(key: K, opts?: { user?: UserRef }): Promise<CompVal<K> | undefined>;
      delete(key: string, opts?: { user?: UserRef }): Promise<void>;
      /** Read-through compute on /c/v1/compute/<key> miss; result cached ttlMs (default 60 s). */
      value<K extends string>(key: K, opts?: { ttlMs?: number }): { get compute(): HookPoint<ComputeContext<K>>; set compute(h: HookSlot<ComputeContext<K>, CompVal<K>>) };
    }
    type HttpMethod = "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
    interface HttpContext extends BaseContext {
      readonly request: Request; readonly params: Readonly<Record<string, string>>; readonly query: URLSearchParams;
      readonly auth: { readonly kind: "pk" | "sk"; readonly keyId: string };
    }
    interface HttpApi { route(spec: `${HttpMethod} /${string}`): { get handle(): HookPoint<HttpContext>; set handle(h: HookSlot<HttpContext, Response | JsonValue>) } }
    interface IncomingWebhookContext extends BaseContext {
      readonly webhook: { readonly id: string; readonly name: string; readonly receivedAt: EpochMs; readonly headers: Readonly<Record<string, string>>;
                          readonly body: string; json<T = JsonValue>(): T;
                          /** The scheme that verified the request (incoming_webhooks.create `scheme`). */
                          readonly verified: "standard_webhooks" | "stripe" | "github" | "gitlab" | "gitea" | "slack" | "shopify"
                                           | "twilio" | "jwt" | "basic" | "hmac" | "none" };
    }
    interface WebhooksApi { incoming(name: string): { get receive(): HookPoint<IncomingWebhookContext>; set receive(h: HookSlot<IncomingWebhookContext>) } }
    // ───────── UI Kit (19 §8) ─────────
    /** ctx of ui.props:<item path>: only the requesting user; `props` are the item's static props (its variant's). */
    interface UiPropsContext extends BaseContext {
      readonly item: { readonly id: string; readonly path: string; readonly kind: string; readonly version: string; readonly variant: string | null };
      /** The bound slot: consent_banner, feedback_widget, crash_dialog, in_app[:<message key>], survey[:<srv_id>]. */
      readonly slot: string;
      readonly props: Readonly<JsonObject>;
      readonly locale: string | null;
      /** The rest of the evaluation context (device, app, ctx, geo, request). */
      readonly context: Readonly<JsonObject>;
    }
    /** Merged over the static props, then checked against the item's props_schema; undefined keeps the static props. */
    type UiPropsResult = JsonObject;
    interface UiApi {
      /** A UI Kit item by repo path (`ui/in_app/promo`). */
      item(path: string): {
        /** Hook ui.props:<path> for items with "props": "script" (request path, 200 ms default, 1 s max, fail-open). */
        get props(): HookPoint<UiPropsContext>; set props(h: HookSlot<UiPropsContext, UiPropsResult | undefined>);
      };
    }

    // ───────── Railway (27 §16 idea 1, §18.2) ─────────
    /** ctx of railway.deployChanged: a tracked Railway service's deployment changed status (webhook or poll). */
    interface RailwayDeployContext extends BaseContext {
      readonly deployment: {
        readonly id: string; readonly serviceId: string; readonly service: string | null;
        /** BUILDING, DEPLOYING, SUCCESS, FAILED, CRASHED, REMOVED, SLEEPING … */
        readonly status: string; readonly previousStatus: string | null;
        readonly commitSha: string | null; readonly commitMessage: string | null; readonly author: string | null; readonly branch: string | null;
        readonly url: string | null; readonly at: EpochMs;
        /** webhook: Railway's notification rule; poll: the poller saw the change. */
        readonly source: "webhook" | "poll";
      };
      /** The railway install (`int_…`) that saw it. */
      readonly integrationId: string;
      /** The same event flat (#565): `previous` is the service's status before (any deployment). */
      readonly service: RailwayServiceView; readonly deploymentId: string; readonly status: string;
      readonly previous: string | null; readonly previousDeploymentId: string | null;
      readonly commit: string | null; readonly author: string | null; readonly message: string | null; readonly branch: string | null;
    }

    // ───────── Experiments (05 §8) ─────────
    /** Objects are the experiments.* Op outputs (snake_case). Reads need experiments: "read"; analyze/start/stop/conclude "write". */
    type ExperimentStatus = "draft" | "running" | "stopped" | "concluded" | "archived";
    interface Experiment {
      readonly id: string; readonly key: string; readonly name: string; readonly status: ExperimentStatus;
      readonly flag_key: string; readonly rule_id: string; readonly control_variant: string;
      readonly primary_metric_id: string; readonly started_at: string | null; readonly stopped_at: string | null;
      readonly analysis: Readonly<JsonObject>; readonly decision: Readonly<JsonObject> | null;
      /** Why it stopped: experiments.stop ("manual") or a breached guardrail with stop_on_guardrail. */
      readonly stop_reason: "manual" | "guardrail" | null;
      readonly [field: string]: unknown;
    }
    interface ExperimentVariantResult {
      readonly variant: string; readonly n: number; readonly mean: number; readonly stddev: number; readonly mean_cuped?: number;
      readonly effect?: number; readonly lift?: number; readonly uplift?: { readonly mean: number; readonly stddev: number };
      readonly ci?: readonly [number, number]; readonly p?: number; readonly cs?: readonly [number, number]; readonly p_sequential?: number;
      readonly p_adjusted?: number; readonly significant?: boolean; readonly outcome?: "win" | "loss" | "inconclusive";
      readonly chance_to_win?: number; readonly risk?: number; readonly risk_control?: number;
      readonly harm?: { readonly breached: boolean; readonly p: number | null; readonly bound: number; readonly effect: number };
      readonly error?: string | null;
    }
    interface ExperimentResult {
      readonly engine: "frequentist" | "bayesian"; readonly sequential: boolean; readonly alpha: number; readonly control: string;
      readonly srm: { readonly p: number; readonly ok: boolean; readonly units: Readonly<Record<string, number>> };
      readonly multi_exposed: number; readonly trustworthy: boolean;
      readonly guardrails: { readonly breached: ReadonlyArray<{ readonly metric: string; readonly key?: string; readonly variant: string }>; readonly untested?: ReadonlyArray<{ readonly metric: string; readonly key?: string; readonly variant: string; readonly error: string }> };
      readonly banners: ReadonlyArray<ExperimentBanner>;
      readonly metrics: ReadonlyArray<{
        readonly metric: string; readonly key?: string; readonly role: "primary" | "secondary" | "guardrail";
        readonly type: string; readonly direction: "increase" | "decrease"; readonly exploratory: boolean; readonly cuped: boolean;
        readonly variants: ReadonlyArray<ExperimentVariantResult>;
      }>;
    }
    interface ExperimentBanner {
      readonly level: "error" | "warning" | "info";
      readonly code: "srm_mismatch" | "guardrail_breached" | "stopped_on_guardrail" | "guardrail_untested" | "multi_exposed" | "low_sample" | "metric_error";
      readonly message: string; readonly metric?: string; readonly key?: string; readonly variant?: string;
    }
    interface ExperimentReadout {
      readonly experiment_id: string; readonly key: string; readonly status: ExperimentStatus; readonly computed_at: string | null;
      readonly verdict: "no_data" | "untrustworthy" | "guardrail_breached" | "ship" | "keep_control" | "inconclusive";
      readonly recommended_variant: string | null; readonly shipped_variant: string | null;
      /** Plain-text narrative built from the facts (never contradicts a significance flag). */
      readonly summary: string;
      readonly facts: ReadonlyArray<{
        readonly metric: string; readonly key: string | null; readonly role: "primary" | "secondary" | "guardrail"; readonly variant: string;
        readonly n: number; readonly effect: number | null; readonly relative: boolean; readonly interval: readonly [number, number] | null;
        readonly p: number | null; readonly chance_to_win: number | null; readonly significant: boolean;
        readonly outcome: "win" | "loss" | "inconclusive" | null; readonly harmed: boolean;
      }>;
      readonly banners: ReadonlyArray<ExperimentBanner>;
    }
    /** Per-variant sufficient statistics (x = CUPED covariate or ratio denominator). */
    interface SufficientStats {
      variant: string; n: number; sum_y?: number; sum_y2?: number; sum_x?: number; sum_x2?: number; sum_xy?: number; x_pos?: number;
      q_n?: number; q_nstar?: number; q?: number; q_lower?: number; q_upper?: number;
    }
    interface ExperimentComputeInput {
      control: string; variants: ReadonlyArray<{ variant: string; n: number }>; weights?: Record<string, number>; multi_exposed?: number;
      metrics: ReadonlyArray<{
        metric: string; role?: "primary" | "secondary" | "guardrail";
        type: "binomial" | "mean" | "ratio" | "quantile_unit" | "quantile_event"; direction?: "increase" | "decrease";
        cuped?: boolean; numerator?: "count" | "binomial"; denominator?: "count" | "binomial"; quantile?: number;
        variants: ReadonlyArray<SufficientStats>;
      }>;
      /** Same settings as an experiment's analysis (engine, alpha, sequential, n_star, cuped, prior_sd, correction, ...). */
      analysis?: JsonObject;
    }
    interface ExperimentPowerInput {
      metric?: string; days?: number; mean?: number; sd?: number; mde?: number; nPerArm?: number; alpha?: number; power?: number; arms?: number;
    }
    interface ExperimentPower {
      readonly alpha: number; readonly power: number; readonly arms: number; readonly mean: number; readonly sd: number;
      readonly baseline_units?: number; readonly mde?: number; readonly n_per_arm?: number; readonly n_total?: number;
      readonly n_given?: number; readonly mde_given?: number; readonly power_given?: number;
    }
    interface StoredExperimentResult { readonly experiment_id: string; readonly computed_at: string; readonly window_end: string; readonly result: ExperimentResult }
    interface ExperimentsApi {
      get(key: string): Promise<Experiment>;
      list(opts?: { status?: ExperimentStatus; limit?: number; after?: string }): Promise<{ readonly experiments: ReadonlyArray<Experiment>; readonly next: string | null }>;
      /** The latest stored analysis, null before the first. */
      results(key: string): Promise<StoredExperimentResult | null>;
      /** Analyze now (at most once a minute per experiment). */
      analyze(key: string): Promise<StoredExperimentResult>;
      /** Verdict, recommended variant, facts, banners and a narrative from the latest analysis. */
      readout(key: string): Promise<ExperimentReadout>;
      start(key: string): Promise<Experiment>;
      /** Re-freeze the (edited) rule and start the analysis window over. */
      restart(key: string): Promise<Experiment>;
      stop(key: string): Promise<Experiment>;
      conclude(key: string, variant: string, opts?: { applyFlag?: boolean; comment?: string }): Promise<Experiment>;
      /** The stats engine on statistics the script brings (no experiment, no ClickHouse). */
      compute(input: ExperimentComputeInput): Promise<ExperimentResult>;
      power(input: ExperimentPowerInput): Promise<ExperimentPower>;
      metrics(opts?: { limit?: number; after?: string }): Promise<{ readonly metrics: ReadonlyArray<Readonly<JsonObject>>; readonly next: string | null }>;
    }

    // ───────── Behavior, policies, insight transforms (02 §9.6, §10.9; 05 §8.6) ─────────
    /** behavior.vector needs users: "read". */
    interface BehaviorVector {
      readonly space: string; readonly modelVersion: number; readonly cluster: number;
      /** Top 32 dimensions by |z|, e.g. {"evt:purchase": 1.8}. */
      readonly dims: Readonly<Record<string, number>>;
    }
    interface BehaviorCluster {
      /** 1-based, as in BehaviorVector.cluster. */
      readonly cluster: number; readonly share: number; readonly vectors: number | null;
      readonly centroid: ReadonlyArray<number>;
      /** Input features with the largest |centroid value|, e.g. {"evt:purchase": 1.9}. */
      readonly top: Readonly<Record<string, number>>;
    }
    interface BehaviorApi {
      vector(user: UserRef, space: string): Promise<BehaviorVector | null>;
      /** The space's k-means clusters (Op behavior_spaces.clusters); needs policies: "read". k is 0 without clusters. */
      clusters(space: string, opts?: { version?: number }): Promise<{ readonly modelVersion: number | null; readonly k: number; readonly clusters: ReadonlyArray<BehaviorCluster> }>;
    }
    /** flag key → variant key */
    type PolicyAssignment = Readonly<Record<string, string>>;
    /** A user's row of the last assignment run (margin = gain over control, since = when the assignment began). */
    interface PolicyAssignmentRow {
      readonly assignment: PolicyAssignment; readonly margin: number; readonly sigma: number; readonly cluster: number;
      readonly since: string; readonly changed: boolean; readonly model_version: number; readonly at: string;
    }
    /** Op policies.explain (snake_case like the other Op outputs). */
    interface PolicyExplain {
      readonly policy_id: string; readonly key: string; readonly status: "draft" | "learning" | "active" | "paused" | "halted";
      readonly user_id: string;
      readonly assignment: PolicyAssignment | null;
      readonly reason: "policy" | "explore" | "holdout" | "learning" | "excluded" | "halted" | "paused" | "draft" | "not_served";
      /** The bucket arm of the user's appId (bucket_by user); null without one. */
      readonly arm: "holdout" | "explore" | "exploit" | null;
      /** Each candidate flag as served now. */
      readonly served: Readonly<Record<string, {
        readonly variant: string | null; readonly reason: string; readonly reason_detail: string | null;
        readonly rule_id: string | null; readonly policy_model: number | null;
      }>>;
      readonly vector: { readonly cluster: number; readonly model_version: number; readonly window_end: string } | null;
      /** Every scorer on the user's vector, best margin first; passes = margin > 0 and > minMarginZ · sigma. */
      readonly scores: ReadonlyArray<{
        readonly assignment: PolicyAssignment; readonly key: string; readonly margin: number; readonly sigma: number; readonly passes: boolean;
      }>;
      /** The model's pick now (null = control). */
      readonly choice: PolicyAssignment | null;
      /** model_version is the stored assignment's. */
      readonly model_version: number | null; readonly current_model: number | null; readonly assigned_model: number | null;
      /** true when the model was fitted with deltaSource "observational" (possibly biased). */
      readonly biased: boolean;
      /** "possibly biased (observational)" when biased, else null. */
      readonly badge: string | null;
      readonly row: PolicyAssignmentRow | null;
    }
    /** Op policies.assign: queued, or with wait the run's summary. */
    interface PolicyAssignRun {
      readonly id: string; readonly queued: boolean; readonly busy: boolean;
      readonly run: {
        readonly run_at: string; readonly mode: "full" | "incremental"; readonly model: number; readonly scored: number;
        readonly changed: number; readonly written: number; readonly watermark: number;
      } | null;
    }
    interface PolicyPatch {
      preset?: "conservative" | "balanced" | "aggressive";
      exploreBp?: number; holdoutBp?: number; deltaSource?: "randomized" | "observational"; minMarginZ?: number;
      targets?: ReadonlyArray<{ key: string; weight: number }>; caps?: Readonly<Record<string, number>>; status?: "active" | "paused";
    }
    interface PolicyTargetContext extends BaseContext {
      readonly user: null;
      readonly policy: { readonly key: string; readonly target: string; readonly dims: ReadonlyArray<string> };
    }
    type PolicyTargetResult = { dims: Record<string, number> } | { cohort: CohortKey };
    interface PolicyDecideContext extends BaseContext {
      readonly user: null;
      readonly policy: { readonly key: string; readonly modelVersion: number };
      readonly batch: ReadonlyArray<{
        readonly userId: string; readonly dims: Readonly<Record<string, number>>; readonly current: PolicyAssignment | null;
        readonly scores: ReadonlyArray<{ readonly assignment: PolicyAssignment; readonly margin: number }>;
      }>;
    }
    /** One fitted delta model (Op policies.model; policies.models omits deltas and diagnostics). */
    interface PolicyModel {
      readonly id: string; readonly version: number; readonly space_model_version: number;
      readonly delta_source: "randomized" | "observational";
      /** true when a delta came from observational data; badge is then "possibly biased (observational)". */
      readonly biased: boolean; readonly badge: string | null;
      readonly state: "ready" | "learning" | "blocked"; readonly current: boolean; readonly fitted_at: string;
      /** flag → variant → {n, n_control, source, days, exploitable, delta, raw, se, shrink, theta?, naive?, clusters?} */
      readonly deltas?: Readonly<JsonObject>;
      readonly diagnostics?: Readonly<JsonObject>;
    }
    /** Op policies.results / policies.check: the policy's experiment, arms holdout / explore / policy (05 §8.6.5). */
    interface PolicyResults {
      readonly policy_id: string; readonly key: string; readonly status: "draft" | "learning" | "active" | "paused" | "halted";
      readonly halt_reason: Readonly<JsonObject> | null;
      /** policies.check: this check halted the policy. */
      readonly halted: boolean;
      readonly experiment_id: string | null; readonly experiment_status: string | null; readonly started_at: string | null;
      /** The comparison arm: "holdout", or "explore" without a holdout. */
      readonly control: "holdout" | "explore" | null;
      readonly arms: ReadonlyArray<{ readonly arm: "holdout" | "explore" | "policy"; readonly share: number }>;
      readonly biased: boolean;
      /** "possibly biased (observational)" when biased. */
      readonly badge: string | null;
      readonly readout: Readonly<JsonObject> | null;
      /** {computed_at, window_end, result}; result.vs_explore compares the policy arm with the explore arm. */
      readonly result: Readonly<JsonObject> | null;
    }
    interface PolicyHandle {
      /** The policy (Op policies.get); needs policies: "read". */
      get(): Promise<Readonly<JsonObject>>;
      /** Fits the deltas (Op policies.fit): queued, or with wait the new model. Needs policies: "write". */
      fit(opts?: { wait?: boolean }): Promise<{ readonly id: string; readonly queued: boolean; readonly model: PolicyModel | null }>;
      /** A model with its deltas: version, else the serving one, else the latest (Op policies.model). */
      model(version?: number): Promise<PolicyModel>;
      models(opts?: { limit?: number; after?: string }): Promise<{ readonly models: ReadonlyArray<PolicyModel>; readonly next: string | null }>;
      /** The user's stored assignment (Op policies.assignment); null: none, the flags serve the rule's fallback. */
      assignment(user: UserRef): Promise<PolicyAssignment | null>;
      explain(user: UserRef): Promise<PolicyExplain>;
      /** The latest evaluation (Op policies.results); needs policies: "read". */
      results(): Promise<PolicyResults>;
      /** Analyzes now and halts on harm (Op policies.check, at most once a minute); needs policies: "write". */
      check(): Promise<PolicyResults>;
      /** Dry run on a sample of users (Op policies.preview): arm and variant shares, margins, caps. */
      preview(opts?: { sample?: number; minMarginZ?: number }): Promise<Readonly<JsonObject>>;
      /** Needs policies: "write"; same validation and audit as Op policies.update; status "active" starts or resumes, "paused" pauses. */
      update(patch: PolicyPatch): Promise<void>;
      /** Lifecycle (Ops policies.start/pause/resume/halt); need policies: "write". */
      start(): Promise<Readonly<JsonObject>>;
      pause(): Promise<Readonly<JsonObject>>;
      resume(): Promise<Readonly<JsonObject>>;
      halt(opts?: { note?: string }): Promise<Readonly<JsonObject>>;
      /** Assigns now (Op policies.assign): queued, or with wait run in the call. Needs policies: "write". */
      assign(opts?: { mode?: "full" | "incremental"; wait?: boolean }): Promise<PolicyAssignRun>;
      /** Hook policies.target:<key>: a target of kind "script", computed at each fit. */
      get target(): HookPoint<PolicyTargetContext>; set target(h: HookSlot<PolicyTargetContext, PolicyTargetResult | undefined>);
      /** Hook policies.decide:<key>: per assignment batch; return overrides by user id (null = fallback), others keep the model's choice. */
      get decide(): HookPoint<PolicyDecideContext>; set decide(h: HookSlot<PolicyDecideContext, Record<string, PolicyAssignment | null> | undefined>);
    }
    interface PoliciesApi {
      policy(key: string): PolicyHandle;
      list(opts?: { status?: "draft" | "learning" | "active" | "paused" | "halted"; limit?: number; after?: string }): Promise<{ readonly policies: ReadonlyArray<Readonly<JsonObject>>; readonly next: string | null }>;
    }
    /** Columnar: data[i] holds column i's values. */
    interface InsightTable { columns: ReadonlyArray<{ name: string; type: string }>; data: ReadonlyArray<ReadonlyArray<JsonValue>> }
    type InsightBlock =
      | { type: "chart"; table: string; viz: "line" | "bar" | "area" | "funnel" | "retention" | "pie" | "number"; x?: string; y: ReadonlyArray<string>; breakdown?: string; title?: string }
      | { type: "table"; table: string; columns?: ReadonlyArray<string>; title?: string }
      | { type: "stat"; table: string; column: string; label: string; unit?: "count" | "percent" | "usd_micros" | "ms" }
      | { type: "markdown"; text: string };
    /** A table, or named tables plus a layout of blocks (a view tile). */
    type InsightTransformResult = InsightTable | { tables: Readonly<Record<string, InsightTable>>; blocks: ReadonlyArray<InsightBlock> };
    interface InsightTransformContext extends BaseContext {
      readonly user: null;
      readonly result: InsightTable;
      readonly params: Readonly<Record<string, JsonValue>>;
      readonly meta: { readonly insight: string | null; readonly truncated: boolean };
    }
    type InsightExportFormat = "csv" | "xlsx" | "png" | "pdf";
    /** Overrides of the insight's or dashboard's own variables (15 §5.5). */
    interface InsightRunOptions {
      /** "1h" … "90d", or dateFrom/dateTo (ISO dates or times) */
      range?: string; dateFrom?: string; dateTo?: string;
      interval?: WindowUnit;
      filters?: ReadonlyArray<JsonObject>;
      /** SQL insight params by name */
      params?: JsonObject;
      /** IANA zone; default the project's */
      timezone?: string;
    }
    interface InsightExportOptions extends InsightRunOptions {
      format: InsightExportFormat;
      theme?: "light" | "dark"; scale?: 1 | 2 | 3;
      /** px of the chart at scale 1 (default 960 × 540) */
      width?: number; height?: number;
      /** BCP 47 tag for labels, numbers, day names and the week start (default the project's) */
      locale?: string;
      /** pdf/xlsx: the data table (default true) and the chart image (default true) */
      table?: boolean; chart?: boolean;
    }
    interface InsightsApi {
      /** Hook insights.transform:<name>, sync only, sandbox pool, no capabilities (02 §10.9). */
      transform(name: string): { get run(): HookPoint<InsightTransformContext>; set run(h: HookSlot<InsightTransformContext, InsightTransformResult>) };
      /** Runs a saved insight in this env as the script (capability insights: "read"; SQL insights too; PII-tagged values masked unless pii). */
      run(id: string, opts?: InsightRunOptions): Promise<InsightTable & { readonly meta: JsonObject }>;
      /** A saved insight or a dashboard as a file (R-33, 15 §6), ≤ 8 MiB; pass it as Discord files or Slack attachments. */
      export(target: { insight: string } | { dashboard: string } | { report: string }, opts: InsightExportOptions): Promise<KetFile>;
    }

    // ───────── Connectors (utils.app.db) ─────────
    interface QueryOptions { timeoutMs?: number; maxRows?: number; cacheTtlMs?: number }
    interface SqlResult<R> {
      readonly rows: R[]; readonly rowCount: number; readonly columns: string[]; readonly truncated: boolean;
      /** First keyword of the statement, lowercased ("select", "insert", ...). */
      readonly command: string;
      /** mysql / sqlite: the last AUTO_INCREMENT / rowid of a write, else null. */
      readonly lastInsertId?: number | null;
    }
    interface SqlClient { query<R extends JsonObject = JsonObject>(sql: string, params?: ReadonlyArray<JsonValue>, opts?: QueryOptions): Promise<SqlResult<R>> }
    interface RedisClient {
      get(key: string): Promise<string | null>; mget(keys: ReadonlyArray<string>): Promise<(string | null)[]>;
      hget(key: string, field: string): Promise<string | null>; hgetall(key: string): Promise<Record<string, string>>;
      exists(...keys: string[]): Promise<number>; ttl(key: string): Promise<number>;
      smembers(key: string): Promise<string[]>; sismember(key: string, member: string): Promise<boolean>;
      zscore(key: string, member: string): Promise<number | null>; zrange(key: string, start: number, stop: number): Promise<string[]>;
      /** write mode only */
      set(key: string, value: string, opts?: { pxMs?: number; nx?: boolean }): Promise<"OK" | null>;
      del(...keys: string[]): Promise<number>; incrby(key: string, by: number): Promise<number>;
      hset(key: string, fields: Record<string, string>): Promise<number>; expire(key: string, seconds: number): Promise<boolean>;
      /** Raw command, checked against the connector's read/write command allowlist. */
      command(args: ReadonlyArray<string | number>): Promise<JsonValue>;
    }
    /** Sort keys in order: an object keeps key order only for one key; use pairs for several. */
    type MongoSort = JsonObject | ReadonlyArray<readonly [string, 1 | -1]>;
    /** Filters and documents are extended JSON: {"$oid": hex}, {"$date": iso | ms}, {"$numberDecimal": s}, {"$numberLong": s},
     *  {"$base64": b}. Results come back as plain JSON: ObjectIds as hex strings, dates ISO 8601. */
    interface MongoCollection<T extends JsonObject> {
      findOne(filter: JsonObject, opts?: { projection?: JsonObject; sort?: MongoSort; skip?: number }): Promise<T | null>;
      /** At most maxRows documents (default 1000). */
      find(filter: JsonObject, opts?: { limit?: number; skip?: number; sort?: MongoSort; projection?: JsonObject; hint?: string | JsonObject }): Promise<T[]>;
      countDocuments(filter: JsonObject, opts?: { limit?: number; skip?: number }): Promise<number>;
      estimatedDocumentCount(): Promise<number>;
      distinct(field: string, filter?: JsonObject): Promise<JsonValue[]>;
      /** $out / $merge need write mode; other pipelines get a closing $limit of maxRows. */
      aggregate(pipeline: ReadonlyArray<JsonObject>, opts?: { maxRows?: number }): Promise<JsonObject[]>;
      /** write mode only from here on */
      insertOne(doc: T): Promise<{ insertedId: string }>;
      insertMany(docs: ReadonlyArray<T>): Promise<{ insertedIds: string[]; insertedCount: number }>;   // ≤ 1000
      updateOne(filter: JsonObject, update: JsonObject | ReadonlyArray<JsonObject>, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      updateMany(filter: JsonObject, update: JsonObject | ReadonlyArray<JsonObject>, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      replaceOne(filter: JsonObject, doc: T, opts?: { upsert?: boolean }): Promise<{ matched: number; modified: number; upsertedId: string | null }>;
      deleteOne(filter: JsonObject): Promise<{ deleted: number }>;
      deleteMany(filter: JsonObject): Promise<{ deleted: number }>;
    }
    interface MongoClient { collection<T extends JsonObject = JsonObject>(name: string): MongoCollection<T> }
    interface HttpResult {
      readonly status: number; readonly headers: Readonly<Record<string, string>>;
      /** The text, or {$base64} when not UTF-8; cut at 4 MiB (truncated). */
      readonly body: string | { readonly $base64: string }; readonly truncated: boolean;
      json<T = JsonValue>(): T; text(): string;
    }
    /** Paths are relative to the connector's base URL (no "..", "//", "?" or "#"); read mode sends GET and HEAD only. */
    interface HttpRequestOptions {
      query?: Record<string, string | number | boolean | ReadonlyArray<string | number | boolean>>;
      headers?: Record<string, string>; timeoutMs?: number;
    }
    interface HttpConnectorClient {
      request(method: HttpMethod, path: string, opts?: HttpRequestOptions & { json?: JsonValue; body?: string; body_base64?: string }): Promise<HttpResult>;
      get(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      head(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      delete(path: string, opts?: HttpRequestOptions): Promise<HttpResult>;
      post(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
      put(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
      patch(path: string, json?: JsonValue, opts?: HttpRequestOptions): Promise<HttpResult>;
    }
    /** prometheus, loki and tempo connectors (12 §7.2). Times are unix seconds (values above 1e11 are read as ms) or ISO 8601. */
    type ObsTime = number | string;
    /** A metric series: [unix seconds, value] points; NaN and infinities are null. */
    interface PromSeries { readonly labels: Readonly<Record<string, string>>; readonly points: ReadonlyArray<readonly [number, number | null]> }
    /** At most 500 series and 200 000 points per call (truncated). */
    interface PromResult {
      readonly result_type: "matrix" | "vector" | "scalar" | "string"; readonly series: ReadonlyArray<PromSeries>;
      readonly truncated: boolean; readonly warnings: ReadonlyArray<string>;
    }
    interface PrometheusClient {
      /** Instant query (`GET api/v1/query`). */
      query(expr: string, opts?: { time?: ObsTime }): Promise<PromResult>;
      /** Range query; end defaults to now, start to an hour before, step (seconds or "1m") to range / 250; ≤ 11 000 steps. */
      queryRange(expr: string, opts?: { start?: ObsTime; end?: ObsTime; step?: number | string }): Promise<PromResult & { readonly start: number; readonly end: number; readonly step: number }>;
      series(match: string | ReadonlyArray<string>, opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly series: ReadonlyArray<Readonly<Record<string, string>>>; readonly truncated: boolean }>;
      labels(opts?: { match?: string | ReadonlyArray<string>; start?: ObsTime; end?: ObsTime }): Promise<{ readonly labels: ReadonlyArray<string>; readonly truncated: boolean }>;
      labelValues(label: string, opts?: { match?: string | ReadonlyArray<string>; start?: ObsTime; end?: ObsTime }): Promise<{ readonly values: ReadonlyArray<string>; readonly truncated: boolean }>;
    }
    /** Log lines as [unix seconds, line], at most 5000 in all per call. */
    interface LokiLogs {
      readonly result_type: "streams"; readonly truncated: boolean;
      readonly streams: ReadonlyArray<{ readonly labels: Readonly<Record<string, string>>; readonly entries: ReadonlyArray<readonly [number, string]> }>;
    }
    /** limit 1..5000 lines (default 100), direction backward (default) or forward. */
    interface LokiOptions { limit?: number; direction?: "backward" | "forward" }
    interface LokiClient {
      /** Log queries answer streams, metric queries (rate, count_over_time) series. */
      query(expr: string, opts?: LokiOptions & { time?: ObsTime }): Promise<LokiLogs | PromResult>;
      queryRange(expr: string, opts?: LokiOptions & { start?: ObsTime; end?: ObsTime; step?: number | string }): Promise<LokiLogs | PromResult>;
      logs(expr: string, opts?: LokiOptions & { start?: ObsTime; end?: ObsTime }): Promise<LokiLogs>;
      labels(opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly labels: ReadonlyArray<string>; readonly truncated: boolean }>;
      labelValues(label: string, opts?: { start?: ObsTime; end?: ObsTime }): Promise<{ readonly values: ReadonlyArray<string>; readonly truncated: boolean }>;
    }
    interface TempoSpan {
      readonly span_id: string; readonly parent_span_id: string | null; readonly name: string; readonly kind: string;
      readonly status: "unset" | "ok" | "error"; readonly status_message: string | null; readonly service: string;
      readonly scope: string | null; readonly ts: string; readonly offset_ns: number; readonly duration_ns: number;
      readonly attributes: Readonly<Record<string, JsonValue>>; readonly resource: Readonly<Record<string, JsonValue>>;
    }
    /** The shape of Ket's own trace view; at most 5000 spans (truncated). */
    interface TempoTrace {
      readonly trace_id: string; readonly start: string; readonly duration_ms: number; readonly span_count: number;
      readonly error_count: number; readonly services: ReadonlyArray<string>; readonly spans: ReadonlyArray<TempoSpan>;
      readonly truncated: boolean;
    }
    interface TempoClient {
      /** not_found for an unknown id. */
      trace(id: string): Promise<TempoTrace>;
      /** TraceQL search; limit 1..100 traces (default 20). */
      search(traceql: string, opts?: { start?: ObsTime; end?: ObsTime; limit?: number; spss?: number }): Promise<{ readonly traces: ReadonlyArray<{ readonly trace_id: string; readonly root_service: string | null; readonly root_name: string | null; readonly start: number | null; readonly duration_ms: number | null }> }>;
      tags(opts?: { scope?: "resource" | "span" | "intrinsic" | "event" | "link" }): Promise<{ readonly scopes: ReadonlyArray<{ readonly name: string; readonly tags: ReadonlyArray<string> }> }>;
      tagValues(tag: string, opts?: { q?: string }): Promise<{ readonly values: ReadonlyArray<{ readonly type: string; readonly value: string }>; readonly truncated: boolean }>;
    }
    type ConnectorClient<K> =
      K extends "postgres" | "mysql" | "sqlite" | "clickhouse" ? SqlClient :
      K extends "redis" ? RedisClient : K extends "mongodb" ? MongoClient : K extends "http" ? HttpConnectorClient :
      K extends "prometheus" ? PrometheusClient : K extends "loki" ? LokiClient : K extends "tempo" ? TempoClient :
      SqlClient & RedisClient & MongoClient & HttpConnectorClient & PrometheusClient & LokiClient & TempoClient;   // untyped project: everything, checked at runtime

    // ───────── Secrets & files ─────────
    /** Placeholder string "https://ket-secret.invalid/<name>": a syntactically valid URL (`.invalid` is reserved, RFC 6761), so
     *  `new URL(ref)` and `ref + "/path"` work inside the isolate. Ket substitutes it in outbound URL and header values only
     *  (§5.5); the plaintext never enters JS, so it cannot reach a log line, error or ctx capture. Values are per env. */
    type SecretRef = string & { readonly __ketSecretRef: unique symbol };
    interface SecretsApi {
      ref(name: SecretName): SecretRef;
      /** Plaintext, for SDKs that need the raw value. Any project secret; the bridge scrubs the value from this invocation's logs (§11). */
      get(name: SecretName): Promise<string>;
    }
    interface KetFile { readonly name: string; readonly contentType: string; readonly data: Uint8Array }

    // ───────── Webhook helper payloads ─────────
    interface DiscordMessage {
      content?: string;                 // ≤ 2000 chars (throws "invalid_input" above)
      username?: string; avatarUrl?: string;
      embeds?: ReadonlyArray<JsonObject>;   // ≤ 10
      files?: ReadonlyArray<KetFile>;
      allowedMentions?: { parse?: ReadonlyArray<"everyone" | "users" | "roles">; users?: string[]; roles?: string[] };
      threadId?: string;
    }
    interface SlackMessage {
      text?: string; blocks?: ReadonlyArray<JsonObject>; threadTs?: string;
      /** Uploaded as Slack files (files.getUploadURLExternal + files.completeUploadExternal), shared to `channel`. Incoming-webhook URLs can't carry files, so attachments need `botToken` (files:write) and `channel`. */
      attachments?: ReadonlyArray<KetFile>;
      botToken?: SecretRef; channel?: string;
    }
    interface WebhookResult { readonly ok: boolean; readonly status: number; readonly body: string }
    /** utils.notify (12 §2.5): severity defaults to "info"; dedupKey groups repeats where the channel supports it. */
    interface NotifyMessage { title: string; text: string; severity?: "critical" | "error" | "warning" | "info"; url?: string; dedupKey?: string }

    // ───────── smartDecide ─────────
    interface DecideBase { input?: string | ReadonlyArray<AiMessage> /* default: current AI request's last user message */; instructions?: string; timeoutMs?: number; cacheTtlMs?: number }

    // ───────── utils.trace (13 §23) ─────────
    type TraceAttrs = Record<string, string | number | boolean>;
    interface TraceUtils {
      /** Times `fn` as a child span of the current hook invocation; attributes ≤ 16, values ≤ 1 KiB. */
      span<T>(name: string, fn: () => T | Promise<T>, attrs?: TraceAttrs): Promise<T>;
      /** Adds an event (a log point) to the current span. */
      event(name: string, attrs?: TraceAttrs): void;
      /** The request id (`req_…`) when the hook runs on a request, else null. */
      readonly requestId: string | null;
    }

    // ───────── utils ─────────
    interface Utils {
      now(): EpochMs;                    // coarse: advances on I/O
      /** Start of today in the project timezone. */
      today(): EpochMs;
      days(n: number): number; hours(n: number): number; minutes(n: number): number; seconds(n: number): number;
      /** Parse epoch-s, epoch-ms or ISO-8601 into epoch ms; null when unparseable (for app-sent dates like props.creation_date). */
      time(v: unknown): EpochMs | null;
      int(v: unknown, fallback?: number): number;          // parseInt-like, NaN → fallback (default 0)
      float(v: unknown, fallback?: number): number;
      bool(v: unknown): boolean;
      clamp(n: number, min: number, max: number): number;
      hash(input: string, algo?: "sha256" | "murmur3"): string;
      /** Same bucketing as flags: 0..9999 */
      bucket(key: string, salt?: string): number;
      uuid(): string;
      app: { db<N extends Open<Extract<keyof ConnectorMap, string>>>(name: N): ConnectorClient<N extends keyof ConnectorMap ? ConnectorMap[N] : unknown> };
      /** fetch with secret refs, timeout and JSON helpers. Sent as {url_ref, …} straight to bridge op net.fetch (no global fetch);
       *  global fetch() also works for plain URLs via the Egress entrypoint. */
      fetch(url: string | SecretRef, init?: Omit<RequestInit, "headers" | "cache"> & { headers?: Record<string, string | SecretRef>; timeoutMs?: number; /** Response cache (R-35, 16 §15; planned, #319): off unless set; "http" follows the response's cache headers (RFC 9111). The response carries ket-cache: hit | stale | revalidated | miss | bypass */ cache?: "http" | FetchCacheOptions; json?: JsonValue; /** response body cap in bytes (≤ 8 MiB); a larger body fails with quota_exceeded */ maxBytes?: number; /** Standard Webhooks signature headers from a named secret, computed server side */ sign?: { secret: string; id?: string } }): Promise<Response>;
      /** Built on utils.fetch; multipart when files are present. */
      discordWebhook(url: string | SecretRef, msg: DiscordMessage): Promise<WebhookResult>;
      slackWebhook(url: string | SecretRef, msg: SlackMessage): Promise<WebhookResult>;
      /** sign: Standard Webhooks (webhook-id / webhook-timestamp / webhook-signature "v1,<base64 HMAC-SHA256>"), same as every Ket-originated webhook (08 §3.3). */
      webhook(url: string | SecretRef, body: JsonValue, opts?: { method?: "POST" | "PUT"; headers?: Record<string, string | SecretRef>;
              sign?: { secret: SecretName } }): Promise<WebhookResult>;
      /** Sends through a notification_channel integration of the env (Discord, Slack, ntfy, Telegram, …). Background and durable hooks only:
       *  a sync request-path hook gets forbidden_capability (reason notify). Needs capabilities({ notify: ["<name>"] }). */
      notify(integration: string, msg: NotifyMessage): Promise<{ ok: true } | { ok: false; error: string }>;
      file(name: string, content: string | ArrayBuffer | Uint8Array, contentType?: string): KetFile;
      /** scheme "standard-webhooks" checks webhook-id/timestamp/signature headers (5 min tolerance); "raw" checks one HMAC over payload. */
      verifyHmac(opts: { secret: SecretName; payload: string; scheme?: "standard-webhooks" | "raw"; headers?: Record<string, string>;
                         signature?: string; algo?: "sha256" | "sha1"; encoding?: "hex" | "base64" }): Promise<boolean>;
      /** Resolves undefined on timeout or failure (= keep the requested model / no decision). Never throws for deadline. */
      smartDecide(req: DecideBase & { mode: "pickModel"; models: DecidingSet | ReadonlyArray<ModelRef> }): Promise<ModelRef | undefined>;
      smartDecide<T extends string>(req: DecideBase & { mode: "classify"; labels: ReadonlyArray<T> | Readonly<Record<T, string>> }): Promise<T | undefined>;
      smartDecide(req: DecideBase & { mode: "boolean"; question: string }): Promise<boolean | undefined>;
      /** Functions exposed by Elixir hook modules via ext_functions/0 (§13). */
      ext: { readonly [name: string]: (args: JsonObject) => Promise<JsonValue> };
      /** Scratch runs only (§22); elsewhere every call throws forbidden_capability. */
      scratchpad: ScratchpadUtils;
      /** The script's own spans in its invocation's request trace (13 §23); no capability; no-ops outside a recorded request. */
      trace: TraceUtils;
      /** Ad spend rows of spend sources (22 §9.4); needs capabilities({ adSpend: "read" | "write" }). */
      adSpend: AdSpendUtils;
      /** Chart annotations of the script's project (22 §20); needs capabilities({ annotations: "read" | "write" }). */
      annotations: AnnotationsUtils;
      /** Legal documents of the script's project (22 §18); needs capabilities({ legal: "read" | "write" }). */
      legal: LegalUtils;
      /** KRM series, PromQL and monitors of the env (26 §15.2); needs capabilities({ metrics: "read" }). */
      metrics: MetricsApi;
      /** Ket on Railway (27 §18.1); needs capabilities({ railway: "read" }), scale.apply needs railway: "admin". */
      railway: RailwayApi;
      /** Another Ket instance by the name of its integration (21 §10); needs capabilities({ ketPeers: { "<name>": "read" | "write" } }).
       *  `env`: the environment its calls name when they give none. */
      ket: { connect<N extends Open<Extract<keyof PeerMap, string>>>(name: N, opts?: { env?: string }): KetPeerClient<N extends keyof PeerMap ? PeerMap[N] : unknown> };
      /** Traces, logs and metrics of the env and its federated sources (21 §10); needs capabilities({ obs: "read" }). */
      obs: ObsUtils;
      /** Cloudflare (28 §18.1); needs capabilities({ cloudflare: "read" }), setWorkerExport needs cloudflare: "admin". */
      cloudflare: CloudflareApi;
      /** Surveys linked to form platforms (14 §10.4); no capability. */
      surveys: SurveysUtils;
      /** Cap, the proof-of-work CAPTCHA (12 §8); no capability. */
      cap: CapUtils;
    }

    interface CapUtils {
      /** Checks a visitor's Cap token with the Cap server of a `cap` integration (cap.verify). Single use: a second check
       *  of the same token fails. success is true only when Cap accepted it; unavailable: the Cap server did not answer,
       *  so the token was not judged. Allowed in every hook class, within the hook's deadline. */
      verify(integration: string, token: string): Promise<CapResult>;
    }
    interface CapResult {
      success: boolean;
      /** Why not: "Token expired", "Token not found" (used before or made up) … */
      error: string | null;
      unavailable: boolean;
      /** The action the widget was solved for, when it names one. */
      action: string | null;
      riskFlags: ReadonlyArray<string>;
      behavior: JsonObject | null;
    }

    interface SurveysUtils {
      /** A user's own link to a linked survey's platform form (surveys.link): the respondent hidden field carries a
       *  signed token, so the response comes back linked to that user and fires feedback.surveyResponse. Give userId
       *  (the appId) or anonymousId; params are more URL parameters. */
      link(survey: string, opts: { userId?: string; anonymousId?: string; params?: Record<string, string> }): Promise<string>;
    }

    // ───────── Railway (27 §18.1); metrics are read through utils.metrics with the railway.* names ─────────
    type RailwayReplicaStatus = "INITIALIZING" | "RUNNING" | "RESTARTING" | "CRASHED" | "EXITED" | "UNRESPONSIVE" | "STOPPED" | "REMOVING" | "REMOVED";
    interface RailwayReplica {
      id: string; service: string; region: string; deploymentId: string; status: RailwayReplicaStatus;
      node: string | null; clustered: boolean | null; monitor: string;
    }
    interface RailwayLayout { readonly [region: string]: number }
    interface RailwayScaleChange { id: string; state: "pending" | "applying" | "waiting" | "done" | "failed" | "rolled_back"; before: RailwayLayout; after: RailwayLayout; error: string | null }
    interface RailwayEdgeLog {
      requestId: string; ts: EpochMs; method: string; path: string; status: number; totalMs: number; upstreamMs: number;
      edgeRegion: string; replicaId: string; upstreamErrors: string | null; edgeOnly: boolean;
    }
    interface RailwayApi {
      status(): Promise<{ detected: boolean; connected: boolean; project: string | null; environment: string | null; service: string | null; region: string | null; strategy: string }>;
      replicas(q?: { service?: string }): Promise<ReadonlyArray<RailwayReplica>>;
      edgeLog(requestId: string): Promise<RailwayEdgeLog | null>;
      scale: {
        get(q?: { service?: string }): Promise<{ layout: RailwayLayout; max: number | null }>;
        preview(layout: RailwayLayout, q?: { service?: string }): Promise<{ ok: boolean; refusals: ReadonlyArray<string>; warnings: ReadonlyArray<string> }>;
        apply(layout: RailwayLayout, q?: { service?: string; reason?: string }): Promise<RailwayScaleChange>;
      };
    }

    // ───────── Cloudflare (28 §18.1); metrics are read through utils.metrics with the cloudflare.* names ─────────
    interface CloudflareDestination {
      id: string; name: string; signals: ReadonlyArray<"traces" | "logs">; envId: string;
      cloudflareName: string | null; mode: "paste" | "api" | "tail"; lastDeliveryAt: EpochMs | null; itemsLastHour: number;
    }
    interface CloudflareWorker {
      name: string; accountId: string; traces: boolean; logs: boolean;     // exports of this worker to a destination of this env
      destinations: ReadonlyArray<string>; headSamplingRate: number | null; tracked: boolean; lastDeployAt: EpochMs | null;
    }
    interface CloudflareEdgeLog {
      rayId: string; ts: EpochMs; method: string; host: string; path: string; status: number; originStatus: number | null;
      colo: string; cacheStatus: string | null; securityAction: string | null; workerScript: string | null; totalMs: number | null;
    }
    interface CloudflareLogpushJob { id: string; dataset: string; enabled: boolean; lastComplete: EpochMs | null; lastError: string | null }
    interface CloudflareApi {
      destinations(): Promise<ReadonlyArray<CloudflareDestination>>;
      /** The workers of the env's Cloudflare connections, read from Cloudflare now. */
      workers(): Promise<ReadonlyArray<CloudflareWorker>>;
      /** The HTTP row of a ray id (with or without -SJC) or a `req_…` id; null when no Logpush row arrived. */
      edgeLog(rayOrRequestId: string): Promise<CloudflareEdgeLog | null>;
      logpushJobs(): Promise<ReadonlyArray<CloudflareLogpushJob>>;
      /** Turns the export of a worker to this env's destinations on or off at Cloudflare. The next `wrangler deploy` undoes it
       *  unless `wranglerDiff` goes into the worker's wrangler.toml. */
      setWorkerExport(worker: string, q: { traces?: boolean; logs?: boolean }): Promise<{ ok: boolean; wranglerDiff: string }>;
    }

    // ───────── metrics (26 §15.2) ─────────
    interface MetricPoint { ts: EpochMs; value: number; min?: number; max?: number; p95?: number }
    interface MetricSeries { metric: string; monitor: string; labels: Readonly<Record<string, string>>; points: ReadonlyArray<MetricPoint> }
    interface MetricsQuery {
      metric: string; monitors?: ReadonlyArray<string>; labels?: Readonly<Record<string, string>>;
      aggregation?: "avg" | "min" | "max" | "p95" | "last" | "sum" | "rate" | "increase";
      groupBy?: ReadonlyArray<string>; since: EpochMs; until?: EpochMs; stepMs?: number;
    }
    interface Monitor {
      id: string; name: string; state: "pending" | "online" | "degraded" | "offline" | "disabled";
      lastSeenAt: EpochMs | null; version: string | null; os: string | null; arch: string | null; labels: Readonly<Record<string, string>>;
    }
    interface MetricsApi {
      /** krm_metrics.query: monitors by name, id or glob; null buckets (gaps) are left out of points. */
      query(q: MetricsQuery): Promise<ReadonlyArray<MetricSeries>>;
      /** krm_metrics.latest: the newest point of each series within the last 5 minutes. */
      latest(q: Omit<MetricsQuery, "since" | "until" | "stepMs">): Promise<ReadonlyArray<{ metric: string; monitor: string; labels: Readonly<Record<string, string>>; ts: EpochMs; value: number }>>;
      /** obs.promql (21 §5.3.4) in the script's env: an instant query at `at`, a range query with since/until/stepMs. */
      promql(query: string, opts?: { at?: EpochMs; since?: EpochMs; until?: EpochMs; stepMs?: number }): Promise<JsonValue>;
      monitors: { list(q?: { state?: Monitor["state"]; label?: string }): Promise<ReadonlyArray<Monitor>>; get(name: string): Promise<Monitor | null> };
    }

    // ───────── Ket peers (21 §10) ─────────
    /** The connected Ket instances and the Ops each one shares, generated by `ket types` from the last handshake. */
    type PeerMap = RegOf<"ketPeers", Record<string, unknown>>;
    type PeerOps<P> = P extends { ops: infer M } ? M : Record<never, never>;
    type PeerOpInput<P, O> = O extends keyof PeerOps<P> ? (PeerOps<P>[O] extends { input: infer I } ? I : JsonObject) : JsonObject;
    /** An Op the generated types do not have answers `any`; the share checks it at run time. */
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    type PeerOpOutput<P, O> = O extends keyof PeerOps<P> ? (PeerOps<P>[O] extends { output: infer R } ? R : any) : any;
    interface PeerCallOptions {
      /** At most this long; never longer than the hook has left. A timeout throws deadline_exceeded. */
      timeoutMs?: number;
      /** The environment of the other instance: id, slug or "project/env". Default: the only shared one, else the one with this env's slug. */
      env?: string;
    }
    interface PeerInfo {
      readonly instanceId: string; readonly name: string | null; readonly ketVersion: string; readonly apiVersion: string;
      readonly dataKinds: ReadonlyArray<string>; readonly mode: "read" | "read_write"; readonly sql: boolean; readonly expiresAt: EpochMs | null;
      readonly environments: ReadonlyArray<{ readonly id: string; readonly slug: string; readonly name: string; readonly kind: string; readonly project: string }>;
    }
    /** A user of the other instance: a snapshot, without the handles of a local User. */
    interface PeerUser {
      readonly id: string; readonly appId: string | null; readonly createdAt: EpochMs | null; readonly lastSeenAt: EpochMs | null;
      readonly props: Readonly<Record<string, JsonValue>>;
    }
    /**
     * Another Ket instance (a `ket` integration). Each method runs one Op there, as far as its share allows: else it throws
     * forbidden_capability with details.peer_scope. Users are named by appId, or by the usr_ id they have on that instance.
     */
    interface KetPeerClient<P = unknown> {
      readonly name: string;
      /** The other instance and what it shares, as of the last handshake (no call). */
      info(): Promise<PeerInfo>;
      /** Any Op of the share, by the types `ket types` generated. The env_id, project_id and org_id of an input are filled in. wait: a long run's end. */
      op<O extends Open<Extract<keyof PeerOps<P>, string>>>(name: O,
        ...args: {} extends PeerOpInput<P, O>
          ? [input?: PeerOpInput<P, O>, opts?: PeerCallOptions & { wait?: boolean }]
          : [input: PeerOpInput<P, O>, opts?: PeerCallOptions & { wait?: boolean }]): Promise<PeerOpOutput<P, O>>;
      /** One read-only SELECT over the shared data. `params` are the values of its {name:Type} parameters; dialect "raw" is the SQL of the other
       *  instance's analytics backend. Needs a share with sql on and pii raw. */
      sql<R extends JsonObject = JsonObject>(query: string, params?: JsonObject, opts?: PeerCallOptions & { dialect?: "ketql" | "raw" }): Promise<SqlResult<R>>;
      /** events.capture there; without a user the event is anonymous. A ctx passes its user. Needs ketPeers "write". */
      readonly events: { trigger(name: string, from?: BaseContext | { user?: UserRef | null; props?: JsonObject; ts?: EpochMs }): Promise<{ id: string }> };
      readonly users: { get(ref: UserRef): Promise<PeerUser | null> };
      readonly insights: Pick<InsightsApi, "run">;
      readonly flags: {
        /** The flag's value there, for a user by appId. */
        get(key: string, user?: UserRef): Promise<FlagValue | undefined>;
        /** Needs ketPeers "write". */
        override(user: UserRef, key: string, variant: string | null, opts?: { ttlMs?: number }): Promise<void>;
      };
      /** set and delete need ketPeers "write". */
      readonly computed: {
        get(key: string, opts?: { user?: UserRef }): Promise<JsonValue | undefined>;
        set(key: string, value: JsonValue, opts?: { user?: UserRef; ttlMs?: number; public?: boolean }): Promise<void>;
        delete(key: string, opts?: { user?: UserRef }): Promise<void>;
      };
    }

    // ───────── Observability queries (21 §4.4, §5.3) ─────────
    interface ObsSourceStatus {
      readonly name: string; readonly type: "local" | "peer" | "integration"; readonly kind: string;
      readonly status: "ok" | "error" | "timeout"; readonly error: string | null; readonly partial: boolean; readonly took_ms: number; readonly items: number;
    }
    interface ObsUtils {
      /** One query over Ket's own telemetry, Ket peers and every federated source at once (obs.query). A source that fails or is slower than
       *  timeoutMs (default 10 s, at most what the hook has left) is listed in `sources` and the others still answer. */
      query(q: { shape: "trace_get" | "trace_search" | "log_search" | "metric_range" | "labels"; query: JsonObject; sources?: "all" | ReadonlyArray<string>; timeoutMs?: number }):
        Promise<{ readonly shape: string; readonly result: JsonObject; readonly sources: ReadonlyArray<ObsSourceStatus>; readonly partial: boolean; readonly cached: boolean }>;
      /** The sources of this env by name, with their signals and health (obs.sources). */
      sources(): Promise<ReadonlyArray<{ readonly name: string; readonly type: "local" | "peer" | "integration"; readonly kind: string; readonly signals: ReadonlyArray<"traces" | "logs" | "metrics">; readonly status: string; readonly error: string | null }>>;
      /** PromQL over the env's metrics: an instant query at `end` (default now), a range query with `start`. */
      promql(query: string, opts?: { start?: EpochMs; end?: EpochMs; stepMs?: number }): Promise<JsonObject>;
      /** LogQL over the env's logs; default the last hour, 100 lines. */
      logql(query: string, opts?: { start?: EpochMs; end?: EpochMs; limit?: number; stepMs?: number }): Promise<JsonObject>;
      /** TraceQL over the env's traces: a search, or with `stepMs` a metrics query. */
      traceql(query: string, opts?: { start?: EpochMs; end?: EpochMs; limit?: number; stepMs?: number }): Promise<JsonObject>;
    }

    // ───────── ad spend (22 §9.4) ─────────
    interface AdSpendRow {
      date: string;                 // YYYY-MM-DD, the platform's reporting day
      spend: number;                // in `currency` major units
      currency?: string;            // default: the source's currency
      platform?: string; accountId?: string;
      campaignId?: string; campaignName?: string; adGroupId?: string; adGroupName?: string; adId?: string;
      impressions?: number; clicks?: number;
      platformConversions?: number; platformConversionValue?: number;  // value in `currency` major units (22 §9.8)
      utmSource?: string; utmMedium?: string; utmCampaign?: string; utmContent?: string; utmTerm?: string;
    }
    interface AdSpendGoal {
      key?: string; name?: string; kind?: "event" | "saved" | "table"; revenue?: boolean; customer?: boolean;
      event?: string; filters?: ReadonlyArray<JsonObject>; count?: "total" | "unique";
      valueProperty?: string; currencyProperty?: string; currency?: string;
      table?: string; columns?: Readonly<Record<string, string>>;
      where?: ReadonlyArray<{ column: string; op: "eq" | "neq" | "gt" | "gte" | "lt" | "lte" | "in" | "nin"; value: JsonValue }>;
    }
    interface AdSpendReportQuery {
      dateRange: { from: string; to?: string };
      compare?: "none" | "previous" | "custom"; compareRange?: { from: string; to?: string };
      /** 22 §10.5: linear, time_decay (halfLifeDays, default 7) and position_based (40/20/40) split a conversion's credit. */
      model?: "first_touch" | "last_touch" | "last_non_direct" | "linear" | "time_decay" | "position_based";
      lookbackDays?: number; halfLifeDays?: number;
      goals?: ReadonlyArray<AdSpendGoal>;
      groupBy?: "channel" | "channel_source" | "platform" | "source" | "campaign" | "ad_group" | "ad" | "utm_medium" | "utm_content" | "utm_term";
      splitBy?: "none" | "platform" | "campaign"; interval?: "day" | "week";
      filterTestAccounts?: boolean; includeUnpaid?: boolean; filters?: ReadonlyArray<JsonObject>; limit?: number;
    }
    interface AdSpendReport {
      model: string; groupBy: string; currency: string; goals: ReadonlyArray<JsonObject>; kpis: ReadonlyArray<string>;
      rows: ReadonlyArray<JsonObject>; unattributed: JsonObject | null; unpaid: JsonObject | null; totals: JsonObject;
      series: ReadonlyArray<JsonObject>; coverage: number | null; coverageTarget: number; truncated: boolean;
      truncatedCounts: { conversions: number; touchpoints: number }; halfLifeDays: number;
      splitBy: string; timezone: string;
    }
    interface AdSpendFix {
      id: string; kind: string; safe: boolean; title: string; op: string | null; input: JsonObject | null;
      preview: ReadonlyArray<JsonObject>; undo: { op: string; input: JsonObject; from_result: ReadonlyArray<string> } | null;
      page: string | null; params: JsonObject | null;
    }
    interface AdSpendDiagnosis {
      ready: number; total: number;
      readiness: ReadonlyArray<{ key: string; ok: boolean; detail: JsonObject | null; fixes: ReadonlyArray<AdSpendFix> }>;
      sources: ReadonlyArray<JsonObject>; coverage: JsonObject; issues: Record<string, number>;
      detected: ReadonlyArray<JsonObject>; fixes: ReadonlyArray<AdSpendFix>; currency: string; analytics_error: string | null;
    }
    interface AdSpendUtils {
      /** Writes rows to a source (id or name), ≤ 10 000 per call: same (date, campaign, ad group, ad) rows are replaced;
       *  replaceDates also removes the source's other rows of those dates. Needs adSpend: "write". */
      upsert(source: string, rows: ReadonlyArray<AdSpendRow>, opts?: { replaceDates?: boolean }): Promise<{ written: number; rejected: ReadonlyArray<{ index: number; reason: string }> }>;
      /** Spend aggregates in the reporting currency. Needs adSpend: "read". */
      query(q: { from: string; to: string; groupBy?: ReadonlyArray<"platform" | "source" | "campaign" | "ad_group" | "ad" | "date">; sources?: ReadonlyArray<string> }): Promise<ReadonlyArray<JsonObject>>;
      /** ROAS and cost per conversion: spend joined with Ket's attribution per model (ad_spend.report; query and goal keys go
       *  snake_case, top-level result keys camelCase). Goals default to the ad spend settings' goals. Needs adSpend: "read" and insights read. */
      report(q: AdSpendReportQuery): Promise<AdSpendReport>;
      /** Why ROAS is empty or wrong, in one call (ad_spend.diagnose): the readiness checklist (ready of 6), source
       *  health, coverage per platform, the UTM audit's issue counts, platforms with paid traffic and no source, and
       *  typed fixes (a safe fix is an Op call with its undo). Needs adSpend: "read" and insights read. */
      diagnose(q?: { dateRange?: JsonObject }): Promise<AdSpendDiagnosis>;
      /** The UTM audit (ad_spend.audit): typed issues with samples and fixes, the spend campaigns and utm_campaign
       *  values of the map picker, coverage per platform. Needs adSpend: "read" and insights read. */
      audit(q?: { dateRange?: JsonObject }): Promise<JsonObject>;
      /** The script source's script_state: cursors and rotated refresh tokens; ≤ 16 KiB. Needs adSpend: "write". */
      state(source: string): Promise<JsonValue | null>;
      setState(source: string, value: JsonValue): Promise<void>;
    }

    // ───────── annotations (22 §20) ─────────
    interface Annotation {
      id: string; text: string; at: EpochMs; endAt: EpochMs | null; kind: string;
      scope: "project" | "dashboard" | "insight"; scopeId: string | null; env: string | null; tags: ReadonlyArray<string>;
    }
    interface AnnotationsUtils {
      /** A moment (at, default now) or a range (endAt); env defaults to the script's env, null = every env. Needs annotations: "write". */
      create(a: { text: string; at?: EpochMs; endAt?: EpochMs; scope?: "project" | "dashboard" | "insight"; scopeId?: string; env?: string | null; tags?: ReadonlyArray<string> }): Promise<Annotation>;
      /** Visible annotations overlapping from..to, newest first (one page). Needs annotations: "read". */
      list(q?: { from?: EpochMs; to?: EpochMs; kinds?: ReadonlyArray<string>; scope?: string; scopeId?: string; tags?: ReadonlyArray<string> }): Promise<ReadonlyArray<Annotation>>;
      /** Manual and API annotations only; automatic ones are hidden, not edited. Needs annotations: "write". */
      update(id: string, patch: { text?: string; at?: EpochMs; endAt?: EpochMs | null; tags?: ReadonlyArray<string> }): Promise<Annotation>;
      delete(id: string): Promise<void>;
    }

    // ───────── legal (22 §18) ─────────
    interface LegalDocument {
      id: string; number: string; type: string; title: string; status: string;
      partyId: string | null; partyName: string | null; version: number;
      effectiveAt: string | null; expiresAt: string | null; tags: ReadonlyArray<string>;
    }
    interface LegalParty {
      legalName: string; address?: string; country?: string; registrationNumber?: string; vatNumber?: string; website?: string;
      groupType?: string; groupKey?: string;                  // the customer account in Ket it stands for
      contacts?: ReadonlyArray<{ name?: string; email?: string; phone?: string; role?: string }>;
      signatory?: { name?: string; title?: string; email?: string };
    }
    interface LegalSigner {
      role?: "party" | "owner" | "witness" | "cc";            // default party; cc only gets the signed copy
      name?: string; email?: string; title?: string;
      memberId?: string; auto?: boolean;                      // a signing authority instead of name and email; auto: their stored signature
      verification?: "link_and_code" | "link"; accessCode?: string;
    }
    interface LegalEnvelope {
      id: string; status: "sent" | "in_progress" | "completed" | "declined" | "expired" | "voided" | "failed";
      sentAt: string | null; expiresAt: string | null; signedAt: string | null;
      sha256: string | null;                                  // of the signed PDF
    }
    interface LegalUtils {
      /** Documents of the project, newest first (one page, at most 200). party is an lgp_ id. Needs legal: "read". */
      documents(q?: { type?: string; party?: string; status?: string; tag?: string; limit?: number }): Promise<ReadonlyArray<LegalDocument>>;
      /** Issues and renders a document from a template key or id, e.g. "ket-dpa"; party is an lgp_ id or a new counterparty.
       *  Dates are YYYY-MM-DD. Nothing is sent. Needs legal: "write". */
      issue(template: string, o?: {
        party?: string | LegalParty; vars?: JsonObject; title?: string; locale?: string;
        effectiveAt?: string; expiresAt?: string; renewalDays?: number; tags?: ReadonlyArray<string>;
      }): Promise<LegalDocument & { sha256: string }>;
      /** One document by id or number, with the SHA-256 of its current PDF (null before the first render) and its newest
       *  signing request. Needs legal: "read". */
      status(document: string): Promise<LegalDocument & { sha256: string | null; envelope: LegalEnvelope | null }>;
      /** Sends a ready document for signature by email. Only documents of a template a member approved for it
       *  (legal_templates.update script_send: true). Needs legal: "write". */
      send(document: string, o: {
        signers: ReadonlyArray<LegalSigner>; order?: "sequential" | "parallel"; message?: string; locale?: string;
        expiryDays?: number; reminderDays?: number; reminderMax?: number;
        /** "ket" or the id or name of an e-signature integration (default: the project's). embedded: it mails nobody,
         *  your app opens legal_envelopes.signing_url for each signer. */
        provider?: string; embedded?: boolean; returnUrl?: string;
      }): Promise<LegalEnvelope>;
    }

    // ───────── scratchpad (§22) ─────────
    type ScratchKind = "user" | "event" | "flag" | "cohort" | "insight" | "crash" | "session" | "dataset";
    interface ScratchContext { readonly kind: ScratchKind; readonly id: string; readonly data: JsonValue }
    /** Page context of a scratch run, loaded through the read Ops with the caller's permissions. */
    interface ScratchpadUtils {
      /** The `context` the run was started with, loaded; null without one. */
      current(): Promise<ScratchContext | null>;
      /** The run's `args` (null when none). */
      args(): JsonValue;
      /** `usr_…` id */
      user(id: string): Promise<JsonObject>;
      event(uuid: string): Promise<JsonObject>;
      flag(key: string): Promise<JsonObject>;
      cohort(id: string): Promise<JsonObject>;
      insight(id: string): Promise<JsonObject>;
      crash(id: string): Promise<JsonObject>;
      /** The session's events, oldest first (at most 1000; `truncated` past that). */
      session(id: string): Promise<{ id: string; events: JsonObject[]; truncated: boolean }>;
      /** An eval dataset (`dst_…` id or slug) with its first 200 entries in the import format (`truncated` past that). */
      dataset(id: string): Promise<{ dataset: JsonObject; entries: DatasetEntry[]; truncated: boolean }>;
    }

    interface KetError extends Error { readonly code: "deadline_exceeded" | "forbidden_capability" | "unknown_model" | "unknown_client" | "conflict"
      | "rate_limited" | "quota_exceeded" | "connector_error" | "upstream_error" | "invalid_input" | "not_found" | "unavailable"; readonly details?: JsonObject }
  }

  // ───────── Globals ─────────
  function hook<C, R>(options: Ket.HookOptions<C>, handler: Ket.Handler<C, R>): Ket.HookDef<C, R>;
  /** Declare what this script may do. Evaluated at manifest extraction; new capabilities need approval on deploy.
   *  `"all"` requests every capability at its widest level, including ones later Ket versions add (R-26). */
  function capabilities(caps: Ket.Capabilities | "all"): void;
  const events: Ket.EventsApi;
  const users: Ket.UsersApi;
  const sessions: Ket.SessionsApi;
  const cohorts: Ket.CohortsApi;
  const crash: Ket.CrashApi;
  const feedback: Ket.FeedbackApi;
  const krm: Ket.KrmApi;
  const railway: Ket.RailwayHooksApi;
  /** Hooks on your Cloudflare Workers; utils.cloudflare reads the workers, Logpush jobs and edge logs. */
  const cloudflare: Ket.CloudflareHooksApi;
  const ai: Ket.AiApi;
  const flags: Ket.FlagsApi;
  const journeys: Ket.JourneysApi;
  const messaging: Ket.MessagingApi;
  const schedules: Ket.SchedulesApi;
  const jobs: Ket.JobsApi;
  const computed: Ket.ComputedApi;
  const experiments: Ket.ExperimentsApi;
  const http: Ket.HttpApi;
  const webhooks: Ket.WebhooksApi;
  const secrets: Ket.SecretsApi;
  const utils: Ket.Utils;
  const behavior: Ket.BehaviorApi;
  const policies: Ket.PoliciesApi;
  const insights: Ket.InsightsApi;
  const ui: Ket.UiApi;
}
