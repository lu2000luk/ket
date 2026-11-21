// The #63 delivery contract: the 05 §6.2 evaluate envelope, typed reads (R-14), the §6.4 client
// stream, and the §6.5 bootstrap round trip from the server client into the browser.
import { describe, expect, test, vi } from "vitest";
import { init as nodeInit } from "../src/node.ts";
import { adv, fake, mk, mockEdge, tick } from "./helpers.ts";

const EVAL = "/f/v1/evaluate";
const STREAM = "/f/v1/stream";
const enc = new TextEncoder();

/** A fake `text/event-stream` response the test writes events into. */
function sse() {
  let ctl!: ReadableStreamDefaultController<Uint8Array>;
  const s = {
    cancelled: false,
    res: new Response(
      new ReadableStream<Uint8Array>({
        start: (c) => {
          ctl = c;
        },
        cancel: () => {
          s.cancelled = true;
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    ),
    /** One event; `split` sends it in two chunks to exercise the line buffer. */
    send(event: string, data: unknown, split = false) {
      const t = `event: ${event}\r\ndata: ${JSON.stringify(data)}\r\n\r\n`;
      if (split) {
        ctl.enqueue(enc.encode(t.slice(0, 9)));
        ctl.enqueue(enc.encode(t.slice(9)));
      } else ctl.enqueue(enc.encode(t));
    },
    raw: (t: string) => ctl.enqueue(enc.encode(t)),
    end: () => ctl.close(),
  };
  return s;
}

const exposures = async (edge: ReturnType<typeof mockEdge>, ket: ReturnType<typeof mk>) => {
  await ket.flush();
  return edge
    .kpk()
    .flatMap((d) => d.events)
    .filter((e) => e.event === "$flag_exposure");
};

// 05 §6.2 response, one flag of each R-14 type plus the error and member-list spellings.
const RESPONSE = {
  version: 18342,
  flags: {
    "new-checkout": {
      value: true,
      variant: "on",
      reason: "SPLIT",
      ruleId: "r2",
      fv: 12,
      id: "flg_01",
      experimentId: "exp_1",
    },
    banner: { value: "spring", variant: "a", reason: "TARGETING_MATCH", ruleId: "r1", fv: 3 },
    ratio: { value: 0.25, variant: "q", reason: "DEFAULT", fv: 1 },
    seats: { value: 10, variant: "ten", reason: "DEFAULT", fv: 2 },
    half: { value: 2.5, variant: "x", reason: "DEFAULT", fv: 2 },
    size: { value: "large", variant: "l", reason: "DEFAULT", fv: 4, enum: ["small", "large"] },
    tier: { value: "gold", variant: "g", reason: "DEFAULT", fv: 1, members: ["gold", "free"] },
    limits: { value: { max: 5 }, variant: "v", reason: "DEFAULT", fv: 1 },
    list: { value: [1, 2], variant: "v", reason: "DEFAULT", fv: 1 },
    remote: { value: null, reason: "ERROR", errorCode: "NEEDS_REMOTE", fv: 1 },
  },
};

describe("evaluate contract (05 §6.2)", () => {
  test("the request envelope and the per-flag result fields", async () => {
    const edge = mockEdge((r) => (r.path === EVAL ? { body: RESPONSE } : undefined));
    const ket = mk({ consent: "granted", appVersion: "2.4.1" });
    await ket.flags.ready();
    const [r] = edge.flagReqs();
    expect(r.method).toBe("POST");
    expect(r.headers["content-type"]).toBe("application/json");
    expect(JSON.parse(r.body as string)).toEqual({
      context: { user: { anonymousId: ket.anonymousId }, app: { version: "2.4.1" } },
      exposures: "none",
    });
    expect(ket.flags.getDetails("new-checkout", false)).toEqual({
      key: "new-checkout",
      value: true,
      variant: "on",
      reason: "SPLIT",
      ruleId: "r2",
      flagVersion: 12,
      flagId: "flg_01",
      experimentId: "exp_1",
    });
    // An error Ket answered for one flag: the caller's default, with Ket's code, and no exposure.
    expect(ket.flags.getDetails("remote", 5)).toMatchObject({
      value: 5,
      reason: "ERROR",
      errorCode: "NEEDS_REMOTE",
    });
    const ex = await exposures(edge, ket);
    expect(ex.map((e) => e.properties)).toMatchObject([
      {
        $flag: "new-checkout",
        $flag_id: "flg_01",
        $variant: "on",
        $reason: "SPLIT",
        $rule_id: "r2",
        $flag_version: 12,
        $experiment_id: "exp_1",
        $unit: ket.anonymousId,
        $eval_source: "remote",
      },
    ]);
  });

  test("typed reads for all six types; a mismatch gives the default with TYPE_MISMATCH", async () => {
    mockEdge((r) => (r.path === EVAL ? { body: RESPONSE } : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    const f = ket.flags;
    // boolean
    expect(f.isEnabled("new-checkout")).toBe(true);
    expect(f.isEnabled("banner", false)).toBe(false);
    // string, number
    expect(f.getValue("banner", "none")).toBe("spring");
    expect(f.getValue("ratio", 1)).toBe(0.25);
    expect(f.getDetails("banner", 0)).toMatchObject({ value: 0, errorCode: "TYPE_MISMATCH" });
    // integer
    expect(f.getInt("seats", 1)).toBe(10);
    expect(f.getInt("half", 1)).toBe(1);
    expect(f.getInt("banner", 1)).toBe(1);
    // enum: `enum` (05 §4.3) and `members`; the value and the default must both be members
    expect(f.getEnum("size", "small")).toBe("large");
    expect(f.getEnum("size", "medium")).toBe("medium");
    expect(f.getEnum("tier", "free")).toBe("gold");
    expect(f.getEnum("seats", "small")).toBe("small");
    // json
    expect(f.getValue("limits", {} as Record<string, number>)).toEqual({ max: 5 });
    expect(f.getValue("list", [] as unknown[])).toEqual([1, 2]);
    expect(f.getDetails("limits", "x")).toMatchObject({ value: "x", errorCode: "TYPE_MISMATCH" });
    expect(f.getDetails("nope", 1)).toMatchObject({ value: 1, errorCode: "FLAG_NOT_FOUND" });
  });

  test("$active_flags on $crash: the flags read, by variant", async () => {
    const edge = mockEdge((r) => (r.path === EVAL ? { body: RESPONSE } : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.flags.isEnabled("new-checkout");
    ket.flags.peek("banner", "");
    ket.flags.getValue("limits", {});
    let cap: ((e: string, p?: Record<string, unknown>) => void) | undefined;
    ket.use((api) => {
      cap = api.capture;
    });
    cap?.("$crash", { $exception_type: "TypeError" });
    await ket.flush();
    const crash = edge
      .kpk()
      .flatMap((d) => d.events)
      .find((e) => e.event === "$crash");
    expect(crash?.properties?.$active_flags).toEqual({ "new-checkout": "on", limits: "v" });
  });
});

describe("client stream (05 §6.4)", () => {
  test("values then changed; no evaluate while the stream is up", async () => {
    const s = sse();
    const edge = mockEdge((r) => (r.path === STREAM ? s.res : undefined));
    const ket = mk({ consent: "granted" });
    void ket.flags;
    await vi.waitFor(() => expect(edge.streamReqs()).toHaveLength(1));
    const [r] = edge.streamReqs();
    expect(r.method).toBe("POST");
    expect(JSON.parse(r.body as string)).toEqual({
      context: { user: { anonymousId: ket.anonymousId } },
      exposures: "none",
    });
    s.raw(": padding\n\n");
    s.send(
      "values",
      {
        version: 18342,
        flags: {
          "new-checkout": { value: true, variant: "on", reason: "SPLIT", fv: 12 },
          theme: { value: "dark", variant: "d", reason: "DEFAULT", fv: 1 },
        },
      },
      true,
    );
    await ket.flags.ready();
    expect(ket.flags.isEnabled("new-checkout")).toBe(true);
    const seen: unknown[] = [];
    ket.flags.onChange("*", (d) => seen.push([d.key, d.value]));
    s.send("message", { id: "iam_1" }); // in-app messages are not handled here
    s.send("changed", {
      version: 18343,
      flags: { "new-checkout": { value: false, variant: "off", reason: "DISABLED", fv: 13 } },
    });
    await vi.waitFor(() => expect(ket.flags.peek("new-checkout", true)).toBe(false));
    expect(ket.flags.getDetails("theme", "")).toMatchObject({ value: "dark", flagVersion: 1 });
    expect(ket.flags.getDetails("new-checkout", true)).toMatchObject({
      reason: "DISABLED",
      flagVersion: 13,
    });
    expect(seen).toEqual([["new-checkout", false]]);
    expect(edge.flagReqs()).toHaveLength(0);
  });

  test("60 s without data: reconnects with a jittered 0.5-1 s backoff", async () => {
    fake();
    const streams: ReturnType<typeof sse>[] = [];
    const edge = mockEdge((r) => {
      if (r.path !== STREAM) return undefined;
      streams.push(sse());
      return streams[streams.length - 1].res;
    });
    const ket = mk({ consent: "granted" });
    void ket.flags;
    await vi.waitFor(() => expect(streams).toHaveLength(1));
    streams[0].send("values", { version: 1, flags: { f: { value: 1, reason: "DEFAULT" } } });
    await adv(59_000);
    expect(edge.streamReqs()).toHaveLength(1);
    await adv(1_100);
    expect(streams[0].cancelled).toBe(true);
    expect(edge.streamReqs()).toHaveLength(1);
    await adv(1_000);
    expect(edge.streamReqs()).toHaveLength(2);
    // The new connection's values replace the old ones.
    streams[1].send("values", { version: 2, flags: { f: { value: 2, reason: "DEFAULT" } } });
    await vi.waitFor(() => expect(ket.flags.peek("f", 0)).toBe(2));
    expect(edge.flagReqs()).toHaveLength(0);
  });

  test("a dropped stream reconnects; 3 failures in a row fall back to polling every 60 s", async () => {
    fake();
    const edge = mockEdge((r) =>
      r.path === STREAM ? "network" : r.path === EVAL ? { body: RESPONSE } : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready(); // the first failure evaluates, so the page is not left on defaults
    expect(edge.flagReqs()).toHaveLength(1);
    expect(ket.flags.isEnabled("new-checkout")).toBe(true);
    await adv(3_000); // failures 2 and 3: 0.5-1 s, then 1-2 s later (foreground: see flags.test.ts)
    expect(edge.streamReqs().length).toBeGreaterThanOrEqual(3);
    expect(edge.flagReqs()).toHaveLength(1);
    await adv(58_000); // t = 61 s: the poll started at 1.5-3 s
    expect(edge.flagReqs()).toHaveLength(1);
    await adv(3_000);
    expect(edge.flagReqs()).toHaveLength(2);
    await adv(60_000);
    expect(edge.flagReqs()).toHaveLength(3);
    // The stream is still retried meanwhile (backoff up to 30 s), without extra evaluates.
    expect(edge.streamReqs().length).toBeGreaterThan(5);
  });

  test("a server that does not stream (503): polls at once, without retrying the stream", async () => {
    fake();
    const edge = mockEdge((r) =>
      r.path === STREAM ? { status: 503 } : r.path === EVAL ? { body: RESPONSE } : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(edge.flagReqs()).toHaveLength(1);
    await adv(59_000);
    expect(edge.streamReqs()).toHaveLength(1);
    expect(edge.flagReqs()).toHaveLength(1);
    await adv(1_500);
    expect(edge.flagReqs()).toHaveLength(2);
  });

  test("identify closes the stream and reopens it with the new context and user token", async () => {
    const streams: ReturnType<typeof sse>[] = [];
    const edge = mockEdge((r) => {
      if (r.path !== STREAM) return undefined;
      streams.push(sse());
      return streams[streams.length - 1].res;
    });
    const ket = mk({ consent: "granted" });
    void ket.flags;
    await vi.waitFor(() => expect(streams).toHaveLength(1));
    streams[0].send("values", { version: 1, flags: { f: { value: "anon", reason: "DEFAULT" } } });
    await ket.flags.ready();
    ket.identify("u_1", undefined, undefined, { userToken: "t.o.k" });
    await vi.waitFor(() => expect(streams).toHaveLength(2));
    expect(streams[0].cancelled).toBe(true);
    const r = edge.streamReqs()[1];
    expect(r.headers["ket-user-token"]).toBe("t.o.k");
    expect(JSON.parse(r.body as string).context.user).toEqual({
      anonymousId: ket.anonymousId,
      appId: "u_1",
    });
    streams[1].send("values", { version: 1, flags: { f: { value: "u_1", reason: "DEFAULT" } } });
    await vi.waitFor(() => expect(ket.flags.peek("f", "")).toBe("u_1"));
    expect(edge.flagReqs()).toHaveLength(0);
  });
});

describe("SSR bootstrap round trip (05 §6.5)", () => {
  const serverEdge = () =>
    mockEdge((r) =>
      r.path === EVAL && r.headers.authorization === "Bearer ket_sk_boot"
        ? { body: RESPONSE }
        : undefined,
    );

  test("server bootstrap() → JSON in the page → browser reads it synchronously, no evaluate", async () => {
    const edge = serverEdge();
    const server = nodeInit("ket_sk_boot", { host: "https://ket.test" });
    const ctx = { user: { anonymousId: "anon_cookie", props: { plan: "pro" } } };
    const boot = await server.flags.bootstrap(ctx, { keys: ["new-checkout", "size"] });
    await server.shutdown(0);
    const [r] = edge.flagReqs();
    expect(JSON.parse(r.body as string)).toEqual({
      context: ctx,
      keys: ["new-checkout", "size"],
      exposures: "none",
      client_only: true,
    });
    expect(boot).toMatchObject({ version: 18342, anonymousId: "anon_cookie" });
    expect(typeof boot.contextHash).toBe("string");
    expect(boot.flags["new-checkout"]).toEqual({
      key: "new-checkout",
      value: true,
      variant: "on",
      reason: "SPLIT",
      ruleId: "r2",
      flagVersion: 12,
      flagId: "flg_01",
      experimentId: "exp_1",
    });
    expect(boot.flags.tier.enum).toEqual(["gold", "free"]);

    const ket = mk({ consent: "granted", bootstrap: JSON.parse(JSON.stringify(boot)) });
    expect(ket.anonymousId).toBe("anon_cookie");
    expect(ket.flags.isEnabled("new-checkout")).toBe(true);
    expect(ket.flags.getEnum("size", "medium")).toBe("medium"); // members travel with it
    expect(ket.flags.getInt("seats", 0)).toBe(10);
    await ket.flags.ready();
    await tick();
    expect(edge.flagReqs()).toHaveLength(1); // the server's only
    const ex = await exposures(edge, ket);
    expect(ex.map((e) => [e.properties?.$flag, e.properties?.$eval_source])).toEqual([
      ["new-checkout", "bootstrap"],
      ["seats", "bootstrap"],
    ]);
  });

  test("a blob rendered for another context (hash) is not served; the browser evaluates", async () => {
    const edge = serverEdge();
    const server = nodeInit("ket_sk_boot", { host: "https://ket.test" });
    const boot = await server.flags.bootstrap({ user: { appId: "u_42" } });
    await server.shutdown(0);
    expect(boot.appUserId).toBe("u_42");
    const ket = mk({ consent: "granted", bootstrap: { ...boot, appUserId: undefined } });
    expect(ket.flags.getDetails("new-checkout", false).reason).toBe("ERROR");
    await ket.flags.ready();
    await vi.waitFor(() => expect(edge.flagReqs()).toHaveLength(2));
  });

  test("bootstrap({ clientOnly: false }) asks for every flag", async () => {
    const edge = serverEdge();
    const server = nodeInit("ket_sk_boot", { host: "https://ket.test" });
    await server.flags.bootstrap({ user: { appId: "u_42" } }, { clientOnly: false });
    await server.shutdown(0);
    const [r] = edge.flagReqs();
    expect(JSON.parse(r.body as string)).toEqual({
      context: { user: { appId: "u_42" } },
      exposures: "none",
    });
  });

  test("bootstrap() rejects when Ket answers an error", async () => {
    mockEdge((r) => (r.path === EVAL ? { status: 401 } : undefined));
    const server = nodeInit("ket_sk_boot", { host: "https://ket.test" });
    await expect(server.flags.bootstrap({ user: { appId: "u" } })).rejects.toThrow(/401/);
    await server.shutdown(0);
  });
});
