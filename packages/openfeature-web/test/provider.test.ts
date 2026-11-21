// Conformance-style tests: the provider registered in the real OpenFeature web SDK, over the
// `@ket/js` browser client (happy-dom, fake fetch, no Ket server).
import { init, type Ket, type KetEvent } from "@ket/js";
import {
  ErrorCode,
  OpenFeature,
  ProviderEvents,
  StandardResolutionReasons,
} from "@openfeature/web-sdk";
import { afterEach, describe, expect, test, vi } from "vitest";
import { KetWebProvider } from "../src/index.ts";

type Flags = Record<string, Record<string, unknown>>;
const byUser: Record<string, Flags> = {
  u_1: {
    beta: { value: true, variant: "on", reason: "TARGETING_MATCH", ruleId: "r1", fv: 3 },
    theme: { value: "dark", variant: "dark", reason: "SPLIT" },
    limit: { value: 20, variant: "high", reason: "DEFAULT" },
    cfg: { value: { a: 1 }, variant: "v1", reason: "DEFAULT" },
  },
  u_2: { beta: { value: false, variant: "off", reason: "DEFAULT" } },
  anon: { beta: { value: false, variant: "off", reason: "DEFAULT" } },
};
let evals: { context: { user?: { appId?: string } } }[] = [];
let seen: KetEvent[] = [];
const made: Ket[] = [];

const ket = () => {
  vi.stubGlobal("fetch", async (u: string | URL, i?: RequestInit) => {
    const path = new URL(String(u)).pathname;
    if (path === "/f/v1/evaluate") {
      const b = JSON.parse(String(i?.body));
      evals.push(b);
      const flags = byUser[b.context?.user?.appId ?? "anon"] ?? {};
      return new Response(JSON.stringify({ version: evals.length, flags }), {
        headers: { "content-type": "application/json" },
      });
    }
    return new Response("{}", { headers: { "content-type": "application/json" } });
  });
  const k = init("ket_pk_ofweb", {
    host: "https://ket.test",
    persistence: "memory",
    consent: "granted",
    autocapture: false,
    flushIntervalMs: 3_600_000,
    beforeSend: (e) => {
      seen.push(e);
      return null;
    },
  });
  made.push(k);
  return k;
};
afterEach(async () => {
  await OpenFeature.clearProviders();
  OpenFeature.clearHandlers();
  await OpenFeature.clearContexts();
  for (const k of made.splice(0)) await k.shutdown();
  vi.unstubAllGlobals();
  evals = [];
  seen = [];
});

describe("KetWebProvider in the OpenFeature web SDK", () => {
  test("the context's targeting key becomes the client's user; reads are sync and typed", async () => {
    const k = ket();
    await OpenFeature.setContext({ targetingKey: "u_1" });
    await OpenFeature.setProviderAndWait(new KetWebProvider(k));
    expect(k.appUserId).toBe("u_1");
    expect(evals.at(-1)?.context.user?.appId).toBe("u_1");
    const c = OpenFeature.getClient();
    expect(c.getBooleanDetails("beta", false)).toMatchObject({
      value: true,
      variant: "on",
      reason: StandardResolutionReasons.TARGETING_MATCH,
      flagMetadata: { ruleId: "r1", flagVersion: 3 },
    });
    expect(c.getStringValue("theme", "light")).toBe("dark");
    expect(c.getNumberValue("limit", 0)).toBe(20);
    expect(c.getObjectValue("cfg", {})).toEqual({ a: 1 });
    expect(c.getBooleanDetails("missing", true)).toMatchObject({
      value: true,
      errorCode: ErrorCode.FLAG_NOT_FOUND,
    });
    expect(c.getNumberDetails("theme", 1)).toMatchObject({
      value: 1,
      errorCode: ErrorCode.TYPE_MISMATCH,
    });
    // a read is an exposure, as with ket.flags.getDetails
    await k.flush();
    expect(seen.some((e) => e.event === "$flag_exposure")).toBe(true);
  });

  test("a context change re-identifies and re-evaluates; changes are ConfigurationChanged events", async () => {
    const k = ket();
    await OpenFeature.setContext({ targetingKey: "u_1" });
    await OpenFeature.setProviderAndWait(new KetWebProvider(k));
    const c = OpenFeature.getClient();
    const changed = vi.fn();
    const ctxChanged = vi.fn();
    c.addHandler(ProviderEvents.ConfigurationChanged, (d) => changed(d?.flagsChanged));
    c.addHandler(ProviderEvents.ContextChanged, ctxChanged);
    await OpenFeature.setContext({ targetingKey: "u_2" });
    expect(k.appUserId).toBe("u_2");
    expect(c.getBooleanValue("beta", true)).toBe(false);
    expect(ctxChanged).toHaveBeenCalled();
    expect(changed).toHaveBeenCalledWith(["beta"]);

    await OpenFeature.setContext({});
    expect(k.appUserId).toBeNull();
  });

  test("track is a Ket event", async () => {
    const k = ket();
    await OpenFeature.setProviderAndWait(new KetWebProvider(k));
    OpenFeature.getClient().track("signup", { value: 1, plan: "pro" });
    await k.flush();
    expect(seen.find((e) => e.event === "signup")?.properties).toMatchObject({
      value: 1,
      plan: "pro",
    });
  });
});
