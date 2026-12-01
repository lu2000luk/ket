// ctx fixtures (03 §15.3): wire snapshots of each hook's context (the `ctx` of the invoke request, 03 §4.1), with
// plausible defaults and deep-merged overrides. Shapes follow the `*Context` types of @ket/script-types.
type Obj = Record<string, unknown>;
type Over = Obj;

const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

/** Deep merge: objects merge, everything else (arrays included) is replaced. */
export function merge<T extends Obj>(base: T, over: Over = {}): T {
  const out: Obj = { ...base };
  for (const [k, v] of Object.entries(over))
    out[k] = isObj(v) && isObj(out[k]) ? merge(out[k] as Obj, v) : v;
  return out as T;
}

const NOW = () => Date.now();
const DAY = 86_400_000;
let n = 0;
const id = (prefix: string) => `${prefix}_local${(++n).toString().padStart(6, "0")}`;

const usage = () => ({
  tokens: 0,
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheWriteTokens: 0,
  costMicros: 0,
  requests: 0,
});
export const usageWindows = (over: Over = {}) =>
  merge(
    Object.fromEntries(["minute", "hour", "day", "week", "month", "year"].map((w) => [w, usage()])),
    over,
  );

const base = (over: Over = {}) =>
  merge(
    {
      env: { id: "env_local", slug: "dev", kind: "development" },
      project: { id: "prj_local", slug: "local", timezone: "UTC" },
      data: {},
      user: null,
    },
    over,
  );

export function user(over: Over = {}): Obj {
  const now = NOW();
  return merge(
    {
      id: "usr_local000001",
      appId: "user-1",
      anonymousId: null,
      verified: true,
      createdAt: now - 30 * DAY,
      identifiedAt: now - 30 * DAY,
      lastSeenAt: now,
      props: {},
      propsLoaded: true,
      devices: [],
      counts: {},
      spending: usageWindows(),
      flags: {},
    },
    over,
  );
}

export function event(name = "signup", over: Over = {}): Obj {
  const now = NOW();
  return base(
    merge(
      {
        event: {
          id: id("evt"),
          name,
          ts: now,
          receivedAt: now,
          props: {},
          sessionId: null,
          deviceId: null,
          source: "sdk",
          context: {},
        },
        user: user(),
        client: null,
        userTriggerCount: 1,
      },
      over,
    ),
  );
}

export function crash(over: Over = {}): Obj {
  const now = NOW();
  return base(
    merge(
      {
        client: "web",
        crash: {
          id: id("crs"),
          ts: now,
          release: "1.0.0",
          platform: "web",
          level: "error",
          handled: false,
          exceptions: [
            {
              type: "TypeError",
              value: "x is undefined",
              frames: [
                {
                  function: "main",
                  filename: "app.js",
                  module: null,
                  lineno: 1,
                  colno: 1,
                  inApp: true,
                },
              ],
            },
          ],
          tags: {},
          fingerprint: ["{{ default }}"],
          breadcrumbs: [],
          fullContent: "TypeError: x is undefined\n  at main (app.js:1:1)",
          symbolicated: "none",
          attachments: [],
        },
        issue: {
          id: id("iss"),
          shortId: "WEB-1",
          title: "TypeError: x is undefined",
          priority: 3,
          status: "unresolved",
          isNew: true,
          isRegression: false,
          newInRelease: true,
          occurrences24h: 1,
          users24h: 1,
          firstSeenAt: now,
        },
        user: user(),
      },
      over,
    ),
  );
}

export function aiRequest(over: Over = {}): Obj {
  return base(
    merge(
      {
        request: {
          id: id("air"),
          api: "openai.chat",
          kind: "chat",
          rawModel: "default",
          messages: [],
          lastUserMessage: "hello",
          params: { tools: 0, stream: false },
          hasImages: false,
          metadata: {},
          estimatedInputTokens: 10,
        },
        requestedModel: { alias: "default" },
        conversation: null,
        spending: usageWindows(),
        virtualKey: null,
        user: user(),
      },
      over,
    ),
  );
}

export function conversation(over: Over = {}): Obj {
  const now = NOW();
  return aiRequest(
    merge(
      {
        conversation: {
          id: id("cnv"),
          externalId: "conv-1",
          length: 1,
          turns: 1,
          usage: usage(),
          model: null,
          reasoningEffort: null,
          startedAt: now,
          lastMessageAt: now,
        },
      },
      over,
    ),
  );
}

export const aiResponse = (over: Over = {}) =>
  aiRequest(
    merge(
      {
        model: { alias: "default" },
        response: {
          status: 200,
          finishReason: "stop",
          usage: usage(),
          latencyMs: 300,
          ttftMs: 120,
          cacheHit: false,
          transformsApplied: [],
        },
      },
      over,
    ),
  );

export const feedback = (over: Over = {}) =>
  base(
    merge(
      {
        feedback: {
          id: id("fbk"),
          ts: NOW(),
          source: "widget",
          text: "Great app",
          rating: 5,
          category: null,
          tags: [],
          sentiment: null,
          url: null,
        },
        user: user(),
      },
      over,
    ),
  );

export const userLifecycle = (over: Over = {}) => base(merge({ user: user() }, over));
export const session = (over: Over = {}) =>
  base(
    merge(
      {
        user: user(),
        session: {
          id: id("ses"),
          startedAt: NOW() - 60_000,
          endedAt: NOW(),
          events: 3,
          entryUrl: null,
        },
      },
      over,
    ),
  );
export const cohort = (key = "power-users", over: Over = {}) =>
  base(merge({ user: user(), cohort: { key, id: id("coh") } }, over));
export const schedule = (name = "nightly", over: Over = {}) =>
  base(merge({ schedule: { name, cron: "0 3 * * *", scheduledAt: NOW() } }, over));
export const job = (name = "job", args: Obj = {}, over: Over = {}) =>
  base(merge({ job: { id: id("job"), name, args, enqueuedAt: NOW() } }, over));
export const compute = (key = "key", over: Over = {}) =>
  base(merge({ key, params: {}, user: user() }, over));
export const http = (method = "GET", url = "https://app.local/x", over: Over = {}) =>
  base(merge({ request: { method, url, headers: {} } }, over));
export const webhook = (name = "incoming", body = "{}", over: Over = {}) =>
  base(merge({ webhook: { name, id: id("whi"), receivedAt: NOW(), headers: {}, body } }, over));
export const flag = (key = "flag", over: Over = {}) =>
  base(
    merge({ key, user: user(), default: { value: false, variant: null, reason: "default" } }, over),
  );
export const budget = (over: Over = {}) =>
  base(
    merge(
      {
        budget: { scope: "user", limitMicros: 1_000_000, spentMicros: 1_200_000, window: "month" },
        user: user(),
      },
      over,
    ),
  );
export const satisfaction = (over: Over = {}) =>
  base(merge({ conversationId: id("cnv"), score: 0.4, signals: {}, user: user() }, over));

/** ctx schema name (hooks.json `ctx_schema`) → fixture, for `forHook`. */
const BY_SCHEMA: Record<string, (over?: Over) => Obj> = {
  EventContext: (o) => event("signup", o),
  TransformContext: (o) => base(merge({ events: [event().event] }, o)),
  UserLifecycleContext: userLifecycle,
  MergeContext: (o) =>
    userLifecycle(merge({ mergedFrom: { id: "usr_local000002", anonymousId: "anon-1" } }, o)),
  UserDeletedContext: (o) =>
    base(merge({ deleted: { id: "usr_local000001", appId: "user-1", dsrId: "dsr_local" } }, o)),
  SessionContext: session,
  CohortContext: (o) => cohort("power-users", o),
  CrashContext: crash,
  BeforeGroupContext: crash,
  FeedbackContext: feedback,
  SurveyContext: (o) =>
    base(merge({ survey: { id: id("svy"), key: "nps" }, answers: {}, user: user() }, o)),
  AiRequestContext: aiRequest,
  ResolveAliasContext: (o) => aiRequest(merge({ alias: "default" }, o)),
  BeforeSendContext: (o) => aiRequest(merge({ model: { alias: "default" } }, o)),
  AiErrorContext: (o) =>
    aiRequest(
      merge(
        {
          model: { alias: "default" },
          error: {
            status: 500,
            code: "upstream_error",
            provider: "local",
            apiType: "openai",
            attempt: 1,
          },
        },
        o,
      ),
    ),
  AiResponseContext: aiResponse,
  ConversationContext: conversation,
  SatisfactionContext: satisfaction,
  BudgetContext: budget,
  EvalScoreContext: (o) =>
    base(
      merge(
        {
          evaluator: { id: "evl_local", slug: "eval", name: "eval", config: {} },
          input: { messages: [{ role: "user", content: "Say hi" }] },
          inputText: "user: Say hi",
          output: "Hi!",
          expected: "Hi!",
          metadata: {},
          runId: "evr_local",
          onlineEvalId: null,
          itemId: "dsi_local",
          requestId: null,
          subject: "default",
        },
        o,
      ),
    ),
  DatasetPreprocessContext: (o) =>
    base(
      merge(
        {
          dataset: { id: "dst_local", slug: "dataset", name: "dataset" },
          entries: [{ id: "dsi_local", input: "Say hi", expected: "Hi!" }],
          batch: { index: 0, size: 1, dryRun: true },
          args: {},
        },
        o,
      ),
    ),
  FlagContext: (o) => flag("flag", o),
  ScheduleContext: (o) => schedule("nightly", o),
  JobContext: (o) => job("job", {}, o),
  ComputeContext: (o) => compute("key", o),
  HttpContext: (o) => http("GET", "https://app.local/x", o),
  IncomingWebhookContext: (o) => webhook("incoming", "{}", o),
};

/** A fixture for any hook id, from its family's ctx schema in hooks.json (`families`); `{}` base for the rest. */
export function forHook(
  hook: string,
  families: { id: string; ctx_schema: string }[],
  over: Over = {},
): Obj {
  const fam = hook.replace(/:.*$/, "").replace(/\.background$/, "");
  const schema = families.find((f) => f.id === fam)?.ctx_schema ?? "";
  const make = BY_SCHEMA[schema];
  return make ? make(over) : base(over);
}
