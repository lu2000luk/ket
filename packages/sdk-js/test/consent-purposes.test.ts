import { describe, expect, test, vi } from "vitest";
import type { ConsentBootstrap } from "../src/index.ts";
import { mk, mockEdge, newKey, settle } from "./helpers.ts";

// 06 §5.3: per-purpose consent, the region bootstrap and the transitions per region (#92).
const PRESENT = 0x4000;
const ANALYTICS = 0x1;
const MARKETING = 0x2;
const ALL = 0x401f;
const COOKIELESS = 0x8000;

const region = (consent_region: string | null, consent_mode: string, extra = {}) =>
  mockEdge((r) =>
    r.path === "/f/v1/bootstrap"
      ? { body: { consent_region, consent_mode, gpc: false, ...extra } }
      : undefined,
  );
const stored = () =>
  Object.keys(localStorage)
    .filter((k) => k.startsWith("ket"))
    .map((k) => localStorage.getItem(k) ?? "")
    .join("\n");
const names = (edge: ReturnType<typeof mockEdge>) =>
  edge.kpk().flatMap((d) => d.events.map((e) => [e.event, e.consent] as const));

describe("auto mode, per region", () => {
  test("opt_in (DE): held in memory until a grant; only the granted purposes are sent", async () => {
    const edge = region("DE", "opt_in", {
      banner: { show: true, version: "b1", reprompt_days: 365, policy_version: null },
    });
    const ket = mk();
    ket.track("a");
    await ket.consent.ready;
    await ket.flush();
    expect(edge.batches()).toHaveLength(0);
    expect(stored()).not.toMatch(/anon_|01/);
    expect([ket.consent.region, ket.consent.mode, ket.consent.needsPrompt]).toEqual([
      "DE",
      "opt_in",
      true,
    ]);
    expect(ket.consent.get()).toEqual({
      analytics: "pending",
      marketing: "pending",
      personalization: "pending",
      replay: "pending",
      ai_logging: "pending",
    });

    ket.consent.set({ analytics: true }, { source: "banner" });
    ket.track("b");
    await ket.flush();
    const bits = PRESENT | ANALYTICS;
    expect(names(edge)).toEqual([
      ["a", bits],
      ["$consent", bits],
      ["b", bits],
    ]);
    const proof = edge.kpk()[0].events.find((e) => e.event === "$consent");
    expect(proof?.properties).toMatchObject({
      purposes: { analytics: "granted", marketing: "denied", personalization: "denied" },
      source: "banner",
      banner_version: "b1",
      gpc: false,
    });
    expect(ket.consent.needsPrompt).toBe(false);
    // storing is allowed now: the identity and the decision are kept
    expect(stored()).toContain(ket.anonymousId);
    expect(stored()).toContain('"cd"');
  });

  test("opt_in (DE): reject all sends only the proof, stores only the decision", async () => {
    const edge = region("DE", "opt_in");
    const ket = mk();
    ket.track("a");
    await ket.consent.ready;
    ket.consent.denyAll({ source: "banner" });
    ket.track("b");
    await ket.flush();
    expect(edge.batches()).toHaveLength(0);
    const [proof] = edge.proofs();
    expect([proof.event, proof.consent]).toEqual(["$consent", PRESENT]);
    expect(proof.uuid).toMatch(/^[0-9a-f-]{36}$/);
    expect(stored()).not.toContain(ket.anonymousId);
    expect(ket.hasOptedOut()).toBe(true);
  });

  test("opt_out (US-CA): sent and stored at once without a recorded state; a marketing revoke", async () => {
    const edge = region("US-CA", "opt_out");
    const ket = mk();
    ket.track("a");
    await ket.flush();
    expect(names(edge)).toEqual([["a", 0]]);
    expect(stored()).toContain(ket.anonymousId);
    const aid = ket.anonymousId;

    ket.consent.set({ marketing: false });
    ket.track("b");
    await ket.flush();
    const bits = ALL & ~MARKETING;
    expect(names(edge).slice(1)).toEqual([
      ["$consent", bits],
      ["b", bits],
    ]);
    // analytics stays: the identity is kept
    expect(ket.anonymousId).toBe(aid);
  });

  test("opt_out: a reload uses the cached mode at once and refreshes it", async () => {
    const key = newKey();
    const edge = region("US", "opt_out");
    const a = mk({}, key);
    await a.flush();
    await a.shutdown();
    const b = mk({}, key);
    b.track("x");
    // the cached opt_out applies before the bootstrap answers: the event is queued, not held
    expect(b.consent.mode).toBe("opt_out");
    await b.flush();
    expect(names(edge)).toEqual([["x", 0]]);
    expect(edge.reqs.filter((r) => r.path === "/f/v1/bootstrap")).toHaveLength(2);
  });

  test("cookieless (NL): nothing stored, bit 15, identify disabled, only analytics", async () => {
    const edge = region("NL", "cookieless");
    const ket = mk();
    ket.track("a");
    await ket.flush();
    ket.identify("u_1");
    ket.consent.grantAll();
    ket.track("b");
    await ket.flush();
    expect(ket.appUserId).toBeNull();
    expect(stored()).toBe("");
    expect(names(edge)).toEqual([
      ["a", COOKIELESS],
      ["$consent", COOKIELESS | PRESENT | ANALYTICS],
      ["b", COOKIELESS | PRESENT | ANALYTICS],
    ]);
    expect(ket.consent.get().marketing).toBe("denied");
  });

  test("a failed bootstrap: sent without a recorded state (the edge decides), nothing stored", async () => {
    const edge = mockEdge((r) => (r.path === "/f/v1/bootstrap" ? "network" : undefined));
    const ket = mk();
    ket.track("a");
    await ket.flush();
    expect(names(edge)).toEqual([["a", 0]]);
    expect(ket.consent.mode).toBeNull();
    expect(stored()).not.toContain(ket.anonymousId);
  });

  test("an SSR bootstrap skips the request", async () => {
    const edge = mockEdge();
    const bootstrap: ConsentBootstrap = { consent_region: "FR", consent_mode: "opt_in" };
    const ket = mk({ consent: { bootstrap } });
    expect([ket.consent.region, ket.consent.mode]).toEqual(["FR", "opt_in"]);
    await ket.flush();
    expect(edge.reqs.filter((r) => r.path === "/f/v1/bootstrap")).toHaveLength(0);
  });
});

describe("revoking and re-prompting", () => {
  test("revoking analytics wipes the identity, the queue and the session; the proof still goes", async () => {
    let down = true;
    const edge = mockEdge((r) =>
      r.path === "/i/v1/batch" && down
        ? "network"
        : r.path === "/f/v1/bootstrap"
          ? { body: { consent_region: "DE", consent_mode: "opt_in" } }
          : undefined,
    );
    const ket = mk();
    ket.consent.grantAll();
    ket.identify("u_1");
    ket.track("queued");
    await ket.flush();
    const aid = ket.anonymousId;
    const tried = edge.batches().length;
    ket.consent.set({ analytics: false });
    down = false;
    await ket.flush();
    await settle();
    expect(ket.anonymousId).not.toBe(aid);
    expect(ket.appUserId).toBeNull();
    // the queued event was dropped, not sent once the network came back
    expect(edge.batches()).toHaveLength(tried);
    expect(edge.proofs().map((p) => p.properties.purposes.analytics)).toEqual(["denied"]);
    // the withdrawal is recorded for the user who withdrew, not the fresh identity
    expect(edge.proofs().map((p) => [p.anonymous_id, p.app_user_id])).toEqual([[aid, "u_1"]]);
    expect(stored()).not.toContain("u_1");
  });

  test("a policy version change and an old decision re-prompt", async () => {
    const key = newKey();
    region("DE", "opt_in");
    const a = mk({ consent: { policyVersion: "1" } }, key);
    await a.consent.ready;
    a.consent.grantAll();
    expect(a.consent.needsPrompt).toBe(false);
    await a.shutdown();

    const b = mk({ consent: { policyVersion: "2" } }, key);
    await b.consent.ready;
    expect([b.consent.needsPrompt, b.consent.get().analytics]).toEqual([true, "pending"]);
    await b.shutdown();

    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 400 * 86_400_000);
    const c = mk({ consent: { policyVersion: "1" } }, key);
    await c.consent.ready;
    expect(c.consent.needsPrompt).toBe(true);
  });

  test("the decision can live in a cookie instead of localStorage", async () => {
    region("DE", "opt_in");
    const ket = mk({ consent: { persistence: "cookie" } });
    await ket.consent.ready;
    ket.consent.set({ analytics: true, marketing: true });
    expect(document.cookie).toMatch(/ket_consent_[^=]+=/);
    expect(stored()).not.toContain('"cd"');
  });
});

describe("integrations", () => {
  test("onChange, the ket:consent DOM event and showSettings", async () => {
    region("DE", "opt_in");
    const ket = mk();
    await ket.consent.ready;
    const seen: string[] = [];
    const off = ket.consent.onChange((s) => seen.push(s.analytics));
    const dom = vi.fn();
    const settings = vi.fn();
    window.addEventListener("ket:consent", dom);
    window.addEventListener("ket:consent-settings", settings);
    ket.consent.grantAll();
    off();
    ket.consent.denyAll();
    ket.consent.showSettings();
    window.removeEventListener("ket:consent", dom);
    window.removeEventListener("ket:consent-settings", settings);
    expect(seen).toEqual(["granted"]);
    expect(dom).toHaveBeenCalledTimes(2);
    expect((dom.mock.calls[1][0] as CustomEvent).detail.analytics).toBe("denied");
    expect(settings).toHaveBeenCalledTimes(1);
  });

  test("Google Consent Mode v2 mirrors decisions to gtag", async () => {
    region("DE", "opt_in");
    const gtag = vi.fn();
    vi.stubGlobal("gtag", gtag);
    const ket = mk({ consent: { googleConsentMode: true } });
    await ket.consent.ready;
    ket.consent.set({ analytics: true });
    expect(gtag).toHaveBeenLastCalledWith("consent", "update", {
      analytics_storage: "granted",
      ad_storage: "denied",
      ad_user_data: "denied",
      ad_personalization: "denied",
      personalization_storage: "denied",
    });
  });

  test("an IAB TCF CMP's purposes become a decision, recorded once per TC string", async () => {
    const edge = region("DE", "opt_in");
    let cb: ((d: unknown, ok: boolean) => void) | undefined;
    vi.stubGlobal("__tcfapi", (cmd: string, _v: number, f: typeof cb) => {
      if (cmd === "addEventListener") cb = f;
    });
    const ket = mk({ consent: { tcf: true } });
    await ket.consent.ready;
    await vi.waitFor(() => expect(cb).toBeDefined()); // the TCF listener is a lazy chunk
    const data = {
      eventStatus: "useractioncomplete",
      gdprApplies: true,
      tcString: "CPtcf",
      purpose: { consents: { 1: true, 7: false, 8: true, 10: true } },
    };
    cb?.(data, true);
    cb?.({ ...data, eventStatus: "tcloaded" }, true);
    await ket.flush();
    expect(ket.consent.get()).toMatchObject({
      analytics: "granted",
      marketing: "denied",
      personalization: "granted",
    });
    const proofs = edge
      .kpk()
      .flatMap((d) => d.events)
      .filter((e) => e.event === "$consent");
    expect(proofs).toHaveLength(1);
    expect(proofs[0].properties).toMatchObject({ source: "tcf", tcf: "CPtcf" });
  });

  test("forgetMe calls the backend hook, then wipes the local identity", async () => {
    mockEdge();
    const onForgetMe = vi.fn();
    const ket = mk({ consent: "granted", onForgetMe });
    ket.identify("u_1");
    const aid = ket.anonymousId;
    await ket.forgetMe();
    expect(onForgetMe).toHaveBeenCalledWith({ anonymousId: aid, appUserId: "u_1" });
    expect([ket.appUserId, ket.anonymousId === aid]).toEqual([null, false]);
  });

  test("respectDNT denies every purpose until a decision", async () => {
    Object.defineProperty(navigator, "doNotTrack", { value: "1", configurable: true });
    const edge = region("US", "opt_out");
    const ket = mk({ consent: { respectDNT: true } });
    ket.track("a");
    await ket.flush();
    expect(edge.batches()).toHaveLength(0);
    expect(ket.consent.get().analytics).toBe("denied");
    delete (navigator as { doNotTrack?: unknown }).doNotTrack;
  });
});
