// Conformance-style tests: the provider registered in the real OpenFeature server SDK, over a Ket
// server client with local rules (fake fetch, no Ket server).
import { init, type KetServer, type KpkEvent } from "@ket/js/node";
import {
  ErrorCode,
  OpenFeature,
  ProviderEvents,
  ProviderStatus,
  StandardResolutionReasons,
} from "@openfeature/server-sdk";
import { afterEach, describe, expect, test, vi } from "vitest";
import { KetProvider, toKetContext } from "../src/index.ts";

type Obj = Record<string, unknown>;
const def = (key: string, type: string, variants: [string, unknown][], more: Obj = {}) => ({
  key,
  id: `flg_${key}`,
  fv: 2,
  type,
  salt: "salt",
  enabled: true,
  variants,
  off: variants[0][0],
  prereq: [],
  targets: [],
  rules: [{ id: "r1", if: ["==", ["v", "user.props.plan"], "pro"], serve: variants.at(-1)?.[0] }],
  default: { serve: variants[0][0] },
  bucketBy: "user",
  track: true,
  locality: "local",
  exp: null,
  ...more,
});
const FLAGS = [
  def("beta", "boolean", [
    ["off", false],
    ["on", true],
  ]),
  def("theme", "string", [
    ["light", "light"],
    ["dark", "dark"],
  ]),
  def("limit", "integer", [
    ["low", 10],
    ["high", 20],
  ]),
  def("ratio", "number", [
    ["half", 0.5],
    ["more", 0.75],
  ]),
  def(
    "size",
    "enum",
    [
      ["s", "small"],
      ["l", "large"],
    ],
    { enum: ["small", "large"] },
  ),
  def("cfg", "json", [
    ["v1", { a: 1 }],
    ["v2", { a: 2 }],
  ]),
];
const payload = (version: number, flags = FLAGS) => ({
  v: 1,
  version,
  flags,
  sets: {},
  regex: {},
  segments: {},
});

const PRO = { targetingKey: "u_1", plan: "pro" };
let rules: unknown = payload(1);
let seen: KpkEvent[] = [];
const made: KetServer[] = [];
const ket = (o: Obj = {}) => {
  vi.stubGlobal("fetch", async (u: string | URL) => {
    const path = new URL(String(u)).pathname;
    if (path === "/f/v1/rules") {
      if (!rules) return new Response("{}", { status: 503 });
      return new Response(JSON.stringify(rules), {
        headers: { "content-type": "application/json" },
      });
    }
    return new Response("{}");
  });
  const k = init("ket_sk_of", {
    host: "https://ket.test",
    flushIntervalMs: 3_600_000,
    crashes: false,
    flags: { stream: false, swrMs: 0, initTimeoutMs: 50 },
    beforeSend: (e) => {
      seen.push(e);
      return null;
    },
    ...o,
  });
  made.push(k);
  return k;
};
afterEach(async () => {
  await OpenFeature.clearProviders();
  OpenFeature.clearHandlers();
  for (const k of made.splice(0)) await k.shutdown(0);
  vi.unstubAllGlobals();
  rules = payload(1);
  seen = [];
});

describe("KetProvider in the OpenFeature server SDK", () => {
  test("typed resolution with Ket's values, variants, reasons and metadata", async () => {
    const k = ket();
    await OpenFeature.setProviderAndWait(new KetProvider(k));
    const c = OpenFeature.getClient();
    expect(await c.getBooleanDetails("beta", false, PRO)).toMatchObject({
      value: true,
      variant: "on",
      reason: StandardResolutionReasons.TARGETING_MATCH,
      flagMetadata: { ruleId: "r1", flagVersion: 2, flagId: "flg_beta" },
    });
    expect(await c.getStringValue("theme", "x", { targetingKey: "u_2" })).toBe("light");
    expect((await c.getStringDetails("theme", "x", {})).reason).toBe(
      k.flags.evaluate({}, "theme", "x").reason,
    );
    expect(await c.getNumberValue("limit", 0, PRO)).toBe(20);
    expect(await c.getNumberValue("ratio", 0, PRO)).toBe(0.75);
    expect(await c.getStringDetails("size", "small", PRO)).toMatchObject({
      value: "large",
      flagMetadata: { enum: "small,large" },
    });
    expect(await c.getObjectValue("cfg", {}, PRO)).toEqual({ a: 2 });
  });

  test("an archived flag resolves its frozen rules with reason STATIC (OD-49); once dropped, the default", async () => {
    rules = payload(1, [
      ...FLAGS,
      def(
        "old",
        "boolean",
        [
          ["off", false],
          ["on", true],
        ],
        { archived: true },
      ),
    ]);
    const k = ket();
    await OpenFeature.setProviderAndWait(new KetProvider(k));
    const c = OpenFeature.getClient();
    expect(await c.getBooleanDetails("old", false, PRO)).toMatchObject({
      value: true,
      variant: "on",
      reason: StandardResolutionReasons.STATIC,
      flagMetadata: { ruleId: "r1" },
    });
    expect(await c.getBooleanValue("old", true, { targetingKey: "u_2" })).toBe(false);

    // 30 days after archiving Ket's payload no longer holds it
    const changed = new Promise<string[] | undefined>((r) =>
      c.addHandler(ProviderEvents.ConfigurationChanged, (d) => r(d?.flagsChanged)),
    );
    rules = payload(2);
    await c.getBooleanValue("beta", false); // swrMs 0: a read refetches the rules
    expect(await changed).toEqual(["old"]);
    expect(await c.getBooleanDetails("old", true, PRO)).toMatchObject({
      value: true,
      errorCode: ErrorCode.FLAG_NOT_FOUND,
    });
  });

  test("errors: not found, type mismatch (also integer and enum checks)", async () => {
    await OpenFeature.setProviderAndWait(new KetProvider(ket()));
    const c = OpenFeature.getClient();
    expect(await c.getBooleanDetails("missing", true)).toMatchObject({
      value: true,
      reason: StandardResolutionReasons.ERROR,
      errorCode: ErrorCode.FLAG_NOT_FOUND,
    });
    expect(await c.getBooleanDetails("theme", false)).toMatchObject({
      value: false,
      errorCode: ErrorCode.TYPE_MISMATCH,
    });
    // an enum read whose default is not a member (R-14), an object read of a number flag
    expect((await c.getStringDetails("size", "huge", PRO)).errorCode).toBe(ErrorCode.TYPE_MISMATCH);
    expect((await c.getObjectDetails("limit", {}, PRO)).errorCode).toBe(ErrorCode.TYPE_MISMATCH);
    expect(await c.getNumberValue("theme", 7)).toBe(7);
  });

  test("not ready without rules (ERROR status), then READY once they arrive", async () => {
    rules = null;
    const k = ket();
    const p = new KetProvider(k);
    await expect(OpenFeature.setProviderAndWait(p)).rejects.toBeTruthy();
    const c = OpenFeature.getClient();
    expect(c.providerStatus).toBe(ProviderStatus.ERROR);
    const ready = new Promise<void>((r) => c.addHandler(ProviderEvents.Ready, () => r()));
    rules = payload(1);
    k.flags.evaluate({}, "beta", false); // a read revalidates in the background
    await ready;
    expect(c.providerStatus).toBe(ProviderStatus.READY);
    expect(await c.getBooleanValue("beta", false, PRO)).toBe(true);
  });

  test("a rules change emits ConfigurationChanged with the changed keys", async () => {
    const k = ket();
    await OpenFeature.setProviderAndWait(new KetProvider(k));
    const c = OpenFeature.getClient();
    const changed = new Promise<string[] | undefined>((r) =>
      c.addHandler(ProviderEvents.ConfigurationChanged, (d) => r(d?.flagsChanged)),
    );
    rules = payload(2, [
      ...FLAGS.filter((f) => f.key !== "theme"),
      def("theme", "string", [["only", "o"]]),
    ]);
    await c.getBooleanValue("beta", false);
    expect(await changed).toEqual(["theme"]);
    expect(await c.getStringValue("theme", "x")).toBe("o");
  });

  test("exposures and track go on the Ket event queue for the context's user", async () => {
    await OpenFeature.setProviderAndWait(new KetProvider(ket()));
    const c = OpenFeature.getClient();
    await c.getBooleanValue("beta", false, { ...PRO, anonymousId: "anon_1" });
    c.track("purchase", { targetingKey: "u_1" }, { value: 9.5, sku: "a" });
    const exp = seen.find((e) => e.event === "$flag_exposure");
    expect(exp).toMatchObject({ app_user_id: "u_1", anonymous_id: "anon_1" });
    expect(exp?.properties).toMatchObject({ $flag: "beta", $variant: "on" });
    expect(seen.find((e) => e.event === "purchase")).toMatchObject({
      app_user_id: "u_1",
      properties: { value: 9.5, sku: "a" },
    });
  });
});

test("toKetContext maps targetingKey, anonymousId, pass-through objects and user props", () => {
  const at = new Date(Date.UTC(2026, 0, 2));
  expect(
    toKetContext({
      targetingKey: "u",
      anonymousId: "anon",
      plan: "pro",
      signup: at,
      group: { company: { id: "acme" } },
      app: { version: "1.2" },
      device: "not-an-object",
    }),
  ).toEqual({
    group: { company: { id: "acme" } },
    app: { version: "1.2" },
    user: {
      appId: "u",
      anonymousId: "anon",
      props: { plan: "pro", signup: at.toISOString(), device: "not-an-object" },
    },
  });
  expect(toKetContext({})).toEqual({});
});
