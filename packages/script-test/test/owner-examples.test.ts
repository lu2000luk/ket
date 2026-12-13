// The owner's four examples (03 §8) run in real workerd with @ket/script-test, producing the routing, User Store
// state and HTTP requests their fixture comments document; plus the 03 §15.3 example verbatim in spirit. Each runs
// twice: the example file and its docs recipe (docs/recipes/<slug>, #613), so the recipes stay working code.
import { after, beforeEach, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  configure,
  expect,
  fixtures,
  invoke,
  kv,
  mockConnector,
  mockFetch,
  mockOp,
  reset,
  stop,
} from "../src/index.ts";
import { recipeScript } from "./recipe.ts";

const ex = (n: string) =>
  fileURLToPath(new URL(`../../script-types/examples/owner-${n}.ts`, import.meta.url));
/** [source, script path] of an owner example and of its docs recipe. */
const both = (n: string, slug: string): [string, string][] => [
  ["example", ex(n)],
  ["recipe", recipeScript(slug)],
];
const HOUR = 3_600_000;
const DAY = 24 * HOUR;

configure({
  root: fileURLToPath(new URL("./", import.meta.url)), // no ket.config here: an empty project
  clients: ["server", "web", "ios"],
  models: [
    { alias: "default", usageDescription: "general purpose" },
    { alias: "cheaper", usageDescription: "fast and cheap" },
    { alias: "getUserHookedIntoProduct__smarterModel", usageDescription: "the best model" },
  ],
  config: { maxFreeUserDiscount: 20, tokenSpendingWarn: 1000 },
});

beforeEach(() => reset());
after(() => stop());

for (const [src, script] of both("1-smart-model-pick", "smart-model-pick"))
  describe(`1. smart model pick (${src})`, () => {
    const hook = "ai.onRequest.initialPickModel";

    test("a user created 2 h ago gets the smarter model", async () => {
      const ctx = fixtures.aiRequest({
        user: fixtures.user({
          props: { creation_date: new Date(Date.now() - 2 * HOUR).toISOString() },
        }),
      });
      const r = await invoke(hook, ctx, { script });
      expect(r.status).toBe("ok");
      expect(r.result).toMatchObject({ alias: "getUserHookedIntoProduct__smarterModel" });
    });

    test("an older user on the default model gets what the decider picks", async () => {
      mockOp("ai.smart_decide", { choice: "cheaper" });
      const ctx = fixtures.aiRequest({ user: fixtures.user({ createdAt: Date.now() - 3 * DAY }) });
      const r = await invoke(hook, ctx, { script });
      expect(r.result).toBe("cheaper");
      expect(r.ops.map((o) => o.op)).toContain("ai.smart_decide");
    });

    test("a decider that takes 2 s keeps the requested model; the invocation is still ok", async () => {
      mockOp(
        "ai.smart_decide",
        () => new Promise((ok) => setTimeout(() => ok({ choice: "cheaper" }), 2000).unref()),
      );
      const ctx = fixtures.aiRequest({ user: fixtures.user({ createdAt: Date.now() - 3 * DAY }) });
      const r = await invoke(hook, ctx, { script });
      expect(r.status).toBe("ok");
      expect(r.result).toBeNull();
    });

    test("the declared capability is required: without ai decide the bridge refuses", async () => {
      const r = await invoke(
        hook,
        fixtures.aiRequest({ user: fixtures.user({ createdAt: Date.now() - 3 * DAY }) }),
        {
          script: fileURLToPath(new URL("./fixtures/no-decide.ts", import.meta.url)),
        },
      );
      expect(r.status).toBe("error");
      expect(r.error?.message).toMatch('ai: ["decide"]');
    });
  });

describe('capabilities("all") (R-26)', () => {
  const script = fileURLToPath(new URL("./fixtures/all-caps.ts", import.meta.url));

  test("every capability check passes: smartDecide, events.trigger, jobs.enqueue", async () => {
    mockOp("ai.smart_decide", { choice: "cheaper" });
    mockOp("jobs.enqueue", { id: "job_1" });
    const ctx = fixtures.aiRequest({ user: fixtures.user({ createdAt: Date.now() - 3 * DAY }) });
    const r = await invoke("ai.onRequest.initialPickModel", ctx, { script });
    expect(r.status).toBe("ok");
    expect(r.result).toBe("cheaper");
    const e = await invoke("events.trigger:signup", fixtures.event("signup"), { script });
    expect(e.status).toBe("ok");
    expect(e.triggered.map((t) => t.name)).toContain("welcome");
    expect(e.ops.map((o) => o.op)).toContain("jobs.enqueue");
  });

  test("the hook variant's allowlist still denies flags.set_state in a request-path hook", async () => {
    const ctx = fixtures.aiRequest({ request: { lastUserMessage: "flip" } });
    const r = await invoke("ai.onRequest.initialPickModel", ctx, { script });
    expect(r.status).toBe("error");
    expect(r.error?.message).toMatch("flags.set_state is not available");
  });
});

for (const [src, script] of both("2-engagement-discount", "engagement-discount"))
  describe(`2. engagement discount (${src})`, () => {
    // the recipe names a real event; the owner's example keeps his placeholder name
    const name = src === "recipe" ? "lesson_completed" : "eventId";
    const user = (verified: boolean) => fixtures.user({ id: "usr_a1", appId: "a1", verified });
    const run = async (verified: boolean, n: number, idem = "e") => {
      for (let i = 1; i <= n; i++) {
        const ctx = fixtures.event(name, {
          user: user(verified),
          userTriggerCount: i,
          invocation: { idempotencyKey: `${idem}${i}` },
        });
        expect((await invoke(`events.trigger:${name}`, ctx, { script })).status).toBe("ok");
      }
    };

    test("11 verified events of a free user → suggestedDiscount 5, and a replay keeps it 5", async () => {
      const plans: string[] = [];
      mockConnector("kv", {
        get: (p: Record<string, unknown>) => {
          plans.push(String((p.args as string[])[0]));
          return "free";
        },
      });
      await run(true, 11);
      expect(kv.get("usr_a1", "suggestedDiscount")).toBe(5);
      expect(plans).toEqual(["plan:a1"]);
      // the same events again (WAL replay / a second node): every write is idempotent per event
      await run(true, 11);
      expect(kv.get("usr_a1", "suggestedDiscount")).toBe(5);
      // new events keep adding, capped by the config
      await run(true, 15, "f");
      expect(kv.get("usr_a1", "suggestedDiscount")).toBe(20);
    });

    test("11 unverified events → no write", async () => {
      mockConnector("kv", { get: "free" });
      await run(false, 11);
      expect(kv.get("usr_a1", "suggestedDiscount")).toBeUndefined();
    });
  });

for (const [src, script] of both("3-server-crash-alert", "server-crash-alert"))
  describe(`3. server crash alert (${src})`, () => {
    const secrets = { alertsWebhook: "https://discord.com/api/webhooks/1/abc" };

    test("a server crash → priority 5 and one multipart POST to the Discord webhook", async () => {
      const discord = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
      const r = await invoke(
        "crash.report",
        fixtures.crash({ client: "server", crash: { fullContent: "boom at main" } }),
        { script, secrets },
      );
      expect(r.status).toBe("ok");
      expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
      expect(discord.calls).toHaveLength(1);
      const call = discord.calls[0];
      expect(call.method).toBe("POST");
      expect(call.url).toBe(secrets.alertsWebhook);
      expect(call.headers["content-type"]).toMatch(/^multipart\/form-data; boundary=/);
      expect(call.body).toContain('name="payload_json"');
      expect(call.body).toContain("@everyone SERVER CRASHED!");
      expect(call.body).toMatch(/name="files\[0\]"; filename="crash.txt"/);
      expect(call.body).toContain("boom at main");
    });

    test("a crash from another client → no call, no effect", async () => {
      const discord = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
      const r = await invoke("crash.report", fixtures.crash({ client: "web" }), {
        script,
        secrets,
      });
      expect(r.effects).toEqual([]);
      expect(discord.calls).toHaveLength(0);
    });

    test("03 §15.3: the plan's script-test example", async () => {
      const fetches = mockFetch({ "https://discord.com/api/webhooks/*": { status: 204 } });
      const r = await invoke("crash.report", fixtures.crash({ client: "server" }), {
        script,
        secrets: { alertsWebhook: "https://discord.com/api/webhooks/1/x" },
      });
      expect(r.effects).toContainEqual({ t: "crash.set_priority", v: 5 });
      expect(fetches.calls[0].body).toContain("SERVER CRASHED");
    });
  });

for (const [src, script] of both("4-long-conversations", "long-conversations"))
  describe(`4. long conversations → cheaper model (${src})`, () => {
    const hook = "ai.conversation.newMessage";

    test("11 messages → cheaper model, long_conversation event with the ctx as data", async () => {
      const ctx = fixtures.conversation({ conversation: { length: 11 } });
      const r = await invoke(hook, ctx, { script });
      expect(r.status).toBe("ok");
      // R-27: an alias ModelRef is the late-bound placeholder the proxy resolves at use time
      expect(r.effects).toContainEqual({
        t: "ai.conversation.set_model",
        model: "$$ket:alias=cheaper",
      });
      expect(r.effects.some((e) => e.t === "ai.conversation.set_model_reasoning_effort")).toBe(
        false,
      );
      expect(r.triggered).toHaveLength(1);
      expect(r.triggered[0]).toMatchObject({
        name: "long_conversation",
        user: "usr_local000001",
        data: { conversation: { length: 11 } },
      });
    });

    test("environment month tokens above tokenSpendingWarn → effort low on the same request", async () => {
      const ctx = fixtures.conversation({
        conversation: { length: 12 },
        spending: { month: { tokens: 5000 } },
      });
      const r = await invoke(hook, ctx, { script });
      expect(r.effects).toContainEqual({
        t: "ai.conversation.set_model_reasoning_effort",
        v: "low",
      });
    });

    test("a short conversation → nothing", async () => {
      const r = await invoke(hook, fixtures.conversation({ conversation: { length: 3 } }), {
        script,
      });
      expect(r.effects).toEqual([]);
      expect(r.triggered).toEqual([]);
    });
  });
