import { describe, expect, test, vi } from "vitest";
import { hash } from "../src/util.ts";
import { adv, fake, mk, mockEdge, newKey, tick } from "./helpers.ts";

const EVAL = "/f/v1/evaluate";
const flagsBody = (flags: Record<string, unknown>, version = 1) => ({ body: { version, flags } });
const checkout = { value: true, variant: "on", reason: "SPLIT", ruleId: "r1", fv: 12 };

const exposures = async (edge: ReturnType<typeof mockEdge>, ket: ReturnType<typeof mk>) => {
  await ket.flush();
  return edge
    .kpk()
    .flatMap((d) => d.events)
    .filter((e) => e.event === "$flag_exposure");
};

describe("remote evaluation", () => {
  test("posts the context with the key, and serves typed values after ready()", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({
            checkout,
            banner: { value: "spring", variant: "a", reason: "SPLIT", fv: 3 },
            limits: { value: { max: 5 }, reason: "STATIC" },
          })
        : undefined,
    );
    const ket = mk({ consent: "granted", appVersion: "2.0.0" });
    await ket.flags.ready();
    const [r] = edge.flagReqs();
    expect(r.headers.authorization).toMatch(/^Bearer ket_pk_/);
    expect(JSON.parse(r.body as string).context).toEqual({
      user: { anonymousId: ket.anonymousId },
      app: { version: "2.0.0" },
    });
    expect(ket.flags.isEnabled("checkout")).toBe(true);
    expect(ket.flags.getValue("banner", "none")).toBe("spring");
    expect(ket.flags.getValue("limits", {} as { max: number })).toEqual({ max: 5 });
    expect(ket.flags.getDetails("checkout", false)).toMatchObject({
      key: "checkout",
      value: true,
      variant: "on",
      reason: "SPLIT",
      ruleId: "r1",
      flagVersion: 12,
    });
    expect(Object.keys(ket.flags.getAll()).sort()).toEqual(["banner", "checkout", "limits"]);
  });

  test("identify re-evaluates for the new unit, with the user token", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL ? flagsBody({ f: { value: true, reason: "X" } }) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.identify("u_1", undefined, undefined, { userToken: "t.o.k" });
    await vi.waitFor(() => expect(edge.flagReqs()).toHaveLength(2));
    const r = edge.flagReqs()[1];
    expect(r.headers["ket-user-token"]).toBe("t.o.k");
    expect(JSON.parse(r.body as string).context.user).toEqual({
      anonymousId: ket.anonymousId,
      appId: "u_1",
    });
  });

  test("reset clears the values and evaluates for the new anonymous id", async () => {
    let n = 0;
    const edge = mockEdge((r) =>
      r.path === EVAL
        ? flagsBody(++n === 1 ? { f: { value: "old", reason: "X" } } : {})
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.peek("f", "d")).toBe("old");
    const seen: unknown[] = [];
    ket.flags.onChange("*", (d) => seen.push(d.value));
    ket.reset();
    expect(ket.flags.peek("f", "d")).toBe("d");
    await vi.waitFor(() => expect(edge.flagReqs()).toHaveLength(2));
  });

  test("a failed evaluation still resolves ready(), and reads give the caller's default", async () => {
    mockEdge((r) => (r.path === EVAL ? { status: 500 } : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.isEnabled("nope", true)).toBe(true);
    expect(ket.flags.getDetails("nope", "d")).toMatchObject({
      value: "d",
      reason: "ERROR",
      errorCode: "FLAG_NOT_FOUND",
    });
  });

  test("before the first answer, reads report not_ready", () => {
    mockEdge(() => undefined);
    const ket = mk({ consent: "granted" });
    expect(ket.flags.getDetails("f", 1)).toMatchObject({
      value: 1,
      reason: "ERROR",
      errorCode: "NOT_READY",
    });
  });

  test("a value of the wrong type gives the default", async () => {
    mockEdge((r) =>
      r.path === EVAL ? flagsBody({ f: { value: "str", reason: "X" } }) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getDetails("f", 5)).toMatchObject({ value: 5, errorCode: "TYPE_MISMATCH" });
  });

  test("getInt and getEnum (R-14): a wrong type or a non-member gives the default", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({
            n: { value: 3, reason: "X" },
            frac: { value: 2.5, reason: "X" },
            size: { value: "large", reason: "X", members: ["small", "large"] },
            gone: { value: "huge", reason: "X", members: ["small", "large"] },
            free: { value: "any", reason: "X" },
          })
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getInt("n", 0)).toBe(3);
    expect(ket.flags.getInt("frac", 1)).toBe(1);
    expect(ket.flags.getInt("size", 7)).toBe(7);
    expect(ket.flags.getEnum("size", "small")).toBe("large");
    expect(ket.flags.getEnum("gone", "small")).toBe("small");
    expect(ket.flags.getEnum("n", "small")).toBe("small");
    // No member list in the payload: any string is accepted.
    expect(ket.flags.getEnum("free", "x")).toBe("any");
    expect(ket.flags.peek("frac", 9, "int")).toBe(9);
    const ex = await exposures(edge, ket);
    expect(ex.map((e) => e.properties?.$flag).sort()).toEqual(["free", "n", "size"]);
  });

  test("getConfig (05 §9): a json flag's object or array, else the default", async () => {
    mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({
            cfg: { value: { limit: 3 }, reason: "X" },
            list: { value: [1, 2], reason: "X" },
            str: { value: "x", reason: "X" },
            nil: { value: null, reason: "X" },
          })
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getConfig("cfg", { limit: 1 })).toEqual({ limit: 3 });
    expect(ket.flags.getConfig("list", [0])).toEqual([1, 2]);
    expect(ket.flags.getConfig("list", { limit: 1 })).toEqual({ limit: 1 });
    expect(ket.flags.getConfig("str", { a: 1 })).toEqual({ a: 1 });
    expect(ket.flags.getConfig("nil", { a: 1 })).toEqual({ a: 1 });
    expect(ket.flags.peek("cfg", { limit: 0 } as never, "config")).toEqual({ limit: 3 });
  });

  test("a flag that disappears (reset, unpublished) notifies its listeners", async () => {
    let on = true;
    mockEdge((r) =>
      r.path === EVAL ? flagsBody(on ? { f: { value: true, reason: "X" } } : {}) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    const seen: unknown[] = [];
    ket.flags.onChange("f", (d) => seen.push(d.value));
    on = false;
    await ket.flags.refresh();
    expect(seen).toEqual([null]);
    expect(ket.flags.peek("f", "d")).toBe("d");
  });

  test("an archived flag (OD-49): its frozen value with reason STATIC, then the caller's default", async () => {
    // within 30 days of archiving Ket keeps evaluating the frozen state (per-user variants stay); after that the
    // flag is gone from the answer and every read falls back to the caller's default
    let archived = true;
    mockEdge((r) =>
      r.path === EVAL
        ? flagsBody(
            archived
              ? { old: { value: "B", variant: "b", reason: "STATIC", ruleId: "r1", fv: 3 } }
              : {},
          )
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getValue("old", "mine")).toBe("B");
    expect(ket.flags.getDetails("old", "mine")).toMatchObject({
      value: "B",
      variant: "b",
      reason: "STATIC",
      ruleId: "r1",
    });
    archived = false;
    await ket.flags.refresh();
    expect(ket.flags.getValue("old", "mine")).toBe("mine");
    expect(ket.flags.isEnabled("old")).toBe(false);
  });

  test("an unchanged JSON value does not notify; a throwing listener does not stop the others", async () => {
    mockEdge((r) =>
      r.path === EVAL ? flagsBody({ cfg: { value: { a: 1 }, reason: "X" } }) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    const seen: unknown[] = [];
    ket.flags.onChange("cfg", () => {
      throw new Error("boom");
    });
    ket.flags.onChange("cfg", (d) => seen.push(d.value));
    await ket.flags.refresh();
    expect(seen).toEqual([]);
    ket.flags.setOverrides({ cfg: { a: 2 } });
    expect(seen).toEqual([{ a: 2 }]);
  });

  test("onChange fires per key and for '*', and stops after unsubscribe", async () => {
    let version = 1;
    mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({ f: { value: version, reason: "X" }, g: { value: 1, reason: "X" } })
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    const f: number[] = [];
    const all: string[] = [];
    const off = ket.flags.onChange("f", (d) => f.push(d.value as number));
    ket.flags.onChange("*", (d) => all.push(d.key));
    await ket.flags.ready();
    expect(f).toEqual([1]);
    expect(all.sort()).toEqual(["f", "g"]);
    version = 2;
    await ket.flags.refresh();
    expect(f).toEqual([1, 2]);
    expect(all.sort()).toEqual(["f", "f", "g"]); // g did not change
    off();
    version = 3;
    await ket.flags.refresh();
    expect(f).toEqual([1, 2]);
  });

  test("setOverrides wins over remote values, for dev and tests", async () => {
    mockEdge((r) =>
      r.path === EVAL ? flagsBody({ f: { value: false, reason: "X" } }) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    const seen: unknown[] = [];
    ket.flags.onChange("f", (d) => seen.push(d.value));
    ket.flags.setOverrides({ f: true, extra: "x" });
    expect(ket.flags.isEnabled("f")).toBe(true);
    expect(ket.flags.getDetails("extra", "")).toMatchObject({ value: "x", reason: "OVERRIDE" });
    expect(seen).toEqual([true]);
    ket.flags.setOverrides({});
    expect(ket.flags.isEnabled("f")).toBe(false);
  });

  test("flags are not evaluated unless used", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted" });
    ket.track("a");
    await ket.flush();
    await tick();
    expect(edge.flagReqs()).toHaveLength(0);
  });
});

describe("exposures", () => {
  test("a read logs one $flag_exposure per (unit, flag, variant) per hour; peek and getAll log none", async () => {
    fake();
    const edge = mockEdge((r) => (r.path === EVAL ? flagsBody({ checkout }) : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.flags.peek("checkout", false);
    ket.flags.getAll();
    ket.flags.isEnabled("checkout");
    ket.flags.getValue("checkout", false);
    ket.flags.isEnabled("missing");
    let ex = await exposures(edge, ket);
    expect(ex).toHaveLength(1);
    expect(ex[0].properties).toMatchObject({
      $flag: "checkout",
      $variant: "on",
      $reason: "SPLIT",
      $rule_id: "r1",
      $flag_version: 12,
      $unit: ket.anonymousId,
      $eval_source: "remote",
    });
    vi.setSystemTime(Date.now() + 61 * 60_000);
    ket.flags.isEnabled("checkout");
    ex = await exposures(edge, ket);
    expect(ex).toHaveLength(2);
  });

  test("a policy result's reasonDetail and policyModel reach the exposure", async () => {
    fake();
    const pol = {
      value: "10%",
      variant: "ten",
      reason: "TARGETING_MATCH",
      reasonDetail: "POLICY",
      ruleId: "r1",
      policyModel: 3,
    };
    const edge = mockEdge((r) => (r.path === EVAL ? flagsBody({ pol }) : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getDetails("pol", "")).toMatchObject({
      reasonDetail: "POLICY",
      policyModel: 3,
    });
    const ex = await exposures(edge, ket);
    expect(ex[0].properties).toMatchObject({
      $reason: "TARGETING_MATCH",
      $reason_detail: "POLICY",
      $rule_id: "r1",
      $policy_model: 3,
    });
  });

  test("track: false on a result logs no exposure; the field stays internal", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({ cfg: { value: { a: 1 }, reason: "STATIC", track: false } })
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    expect(ket.flags.getDetails("cfg", {})).toEqual({
      key: "cfg",
      value: { a: 1 },
      reason: "STATIC",
    });
    expect(await exposures(edge, ket)).toEqual([]);
  });

  test("the unit is the app user once identified", async () => {
    const edge = mockEdge((r) => (r.path === EVAL ? flagsBody({ checkout }) : undefined));
    const ket = mk({ consent: "granted" });
    ket.identify("u_1");
    await ket.flags.ready();
    await vi.waitFor(() => expect(edge.flagReqs().length).toBeGreaterThan(0));
    await ket.flags.refresh();
    ket.flags.isEnabled("checkout");
    const ex = await exposures(edge, ket);
    expect(ex[0].properties.$unit).toBe("u_1");
    expect(ex[0].app_user_id).toBe("u_1");
  });

  test("overrides, errors and UNVERIFIED values log no exposure", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL
        ? flagsBody({ v: { value: true, reason: "UNVERIFIED" }, ok: checkout })
        : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.flags.isEnabled("v");
    ket.flags.getValue("missing", 1);
    ket.flags.setOverrides({ o: true });
    ket.flags.isEnabled("o");
    expect(await exposures(edge, ket)).toHaveLength(0);
  });

  test("a flag Ket marks track: false logs no exposure", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL ? flagsBody({ cfg: { ...checkout, track: false } }) : undefined,
    );
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.flags.isEnabled("cfg");
    expect(await exposures(edge, ket)).toHaveLength(0);
  });
});

describe("bootstrap", () => {
  test("values are available synchronously, with reason STATIC, and no request at init", async () => {
    const edge = mockEdge();
    const ket = mk({
      consent: "granted",
      bootstrap: { flags: { new_checkout: true, theme: "dark" } },
    });
    expect(ket.flags.isEnabled("new_checkout")).toBe(true);
    expect(ket.flags.getValue("theme", "light")).toBe("dark");
    expect(ket.flags.getDetails("theme", "x").reason).toBe("STATIC");
    await ket.flags.ready();
    await tick();
    expect(edge.flagReqs()).toHaveLength(0);
    // The browser logs the exposure on first read, with source bootstrap.
    const ex = await exposures(edge, ket);
    expect(ex.map((e) => e.properties.$eval_source)).toEqual(["bootstrap", "bootstrap"]);
  });

  test("accepts the server bootstrap payload (details objects)", async () => {
    mockEdge();
    const ket = mk({
      consent: "granted",
      bootstrap: { flags: { checkout: { key: "checkout", ...checkout } } },
    });
    expect(ket.flags.getDetails("checkout", false)).toMatchObject({
      variant: "on",
      reason: "SPLIT",
      flagVersion: 12,
    });
  });

  test("an object flag value is a value, not a details payload", () => {
    mockEdge();
    const ket = mk({ consent: "granted", bootstrap: { flags: { cfg: { value: 1, other: 2 } } } });
    expect(ket.flags.getValue("cfg", {} as Record<string, number>)).toEqual({ value: 1, other: 2 });
  });

  test("the bootstrap's anonymous id is adopted on a first visit; a different identity re-evaluates", async () => {
    const edge = mockEdge((r) =>
      r.path === EVAL ? flagsBody({ checkout: { value: false, reason: "SPLIT" } }) : undefined,
    );
    const a = mk({
      consent: "granted",
      bootstrap: { anonymousId: "anon_cookie", flags: { checkout: true } },
    });
    expect(a.anonymousId).toBe("anon_cookie");
    await a.flags.ready();
    expect(edge.flagReqs()).toHaveLength(0);

    // Rendered for another identity: never served (nor exposed); the remote values replace it.
    const key = newKey();
    const pre = mk({ consent: "granted" }, key);
    pre.identify("u_self");
    await pre.shutdown();
    const b = mk(
      { consent: "granted", bootstrap: { appUserId: "u_other", flags: { checkout: true } } },
      key,
    );
    expect(b.flags.getDetails("checkout", false)).toMatchObject({ value: false, reason: "ERROR" });
    await b.flags.ready();
    expect(edge.flagReqs()).toHaveLength(1);
    expect(b.flags.isEnabled("checkout")).toBe(false);
    const ex = await exposures(edge, b);
    expect(ex.map((e) => e.properties?.$eval_source)).toEqual(["remote"]);
  });
});

describe("bootstrap for the server's identity", () => {
  test("a signed-in blob serves a browser that has not identified yet; the hash covers the user", async () => {
    const edge = mockEdge();
    const a = mk({
      consent: "granted",
      bootstrap: {
        anonymousId: "anon_c",
        appUserId: "u_1",
        contextHash: hash("anon_c|u_1"),
        flags: { checkout: true },
      },
    });
    expect(a.flags.isEnabled("checkout")).toBe(true);
    await a.flags.ready();
    expect(edge.flagReqs()).toHaveLength(0);

    const b = mk({
      consent: "granted",
      bootstrap: {
        anonymousId: "anon_d",
        appUserId: "u_1",
        contextHash: hash("anon_d|"),
        flags: { checkout: true },
      },
    });
    expect(b.flags.getDetails("checkout", false).reason).toBe("ERROR");
  });

  test("anonymousIdCookie mirrors the anonymous id on init and reset, and is removed on opt-out", async () => {
    mockEdge();
    const read = () => document.cookie.match(/(?:^|; )ket_aid_t=([^;]*)/)?.[1];
    const ket = mk({ consent: "granted", anonymousIdCookie: "ket_aid_t" });
    expect(read()).toBe(ket.anonymousId);
    const before = ket.anonymousId;
    ket.reset();
    expect(ket.anonymousId).not.toBe(before);
    expect(read()).toBe(ket.anonymousId);
    ket.optOut();
    expect(read()).toBeUndefined();
  });
});

describe("cache and cfg_version", () => {
  test("values are cached per identity and available offline on the next load", async () => {
    const key = newKey();
    let down = false;
    mockEdge((r) => {
      if (r.path !== EVAL) return undefined;
      return down ? "network" : flagsBody({ f: { value: "cached", reason: "SPLIT", fv: 4 } }, 7);
    });
    const a = mk({ consent: "granted" }, key);
    await a.flags.ready();
    await a.shutdown();
    down = true;
    const b = mk({ consent: "granted" }, key);
    expect(b.flags.peek("f", "d")).toBe("cached"); // before the network answers
    await b.flags.ready();
    expect(b.flags.getDetails("f", "d")).toMatchObject({ value: "cached", flagVersion: 4 });
    // A different identity does not read it.
    await b.shutdown();
    const c = mk({ consent: "granted" }, key);
    c.reset();
    await c.flags.ready();
    expect(c.flags.peek("f", "d")).toBe("d");
  });

  test("nothing is cached without persistence", async () => {
    mockEdge((r) => (r.path === EVAL ? flagsBody({ f: { value: 1, reason: "X" } }) : undefined));
    const ket = mk({ consent: "granted", persistence: "memory" });
    await ket.flags.ready();
    expect(Object.keys(localStorage).filter((k) => k.endsWith(":flags"))).toEqual([]);
  });

  test("a changed cfg_version on an ingest response triggers a refetch", async () => {
    let cfg = 10;
    let value = "v1";
    const edge = mockEdge((r) => {
      if (r.path === EVAL) return flagsBody({ f: { value, reason: "X" } });
      if (r.path === "/i/v1/batch")
        return { body: { accepted: 1, duplicate: false, cfg_version: cfg } };
      return undefined;
    });
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    ket.track("a");
    await ket.flush();
    expect(edge.flagReqs()).toHaveLength(1); // first sighting is the baseline
    ket.track("b");
    await ket.flush();
    expect(edge.flagReqs()).toHaveLength(1); // unchanged
    cfg = 11;
    value = "v2";
    ket.track("c");
    await ket.flush();
    await vi.waitFor(() => expect(ket.flags.peek("f", "")).toBe("v2"));
    expect(edge.flagReqs()).toHaveLength(2);
  });

  test("returning to a stale page refreshes after a minute", async () => {
    fake();
    const edge = mockEdge((r) => (r.path === EVAL ? flagsBody({}) : undefined));
    const ket = mk({ consent: "granted" });
    await ket.flags.ready();
    await adv(61_000);
    Object.defineProperty(document, "hidden", { value: false, configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    await adv(1);
    expect(edge.flagReqs()).toHaveLength(2);
    delete (document as { hidden?: unknown }).hidden;
  });
});
