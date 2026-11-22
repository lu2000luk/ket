// @vitest-environment node
// `handleRulesWebhook` (05 §6.5): Ket's `flags.rules_changed` webhook into the edge client's rules cache.
import { createHmac, randomBytes } from "node:crypto";
import { describe, expect, test } from "vitest";
import { handleRulesWebhook, rulesCacheKey } from "../src/edge.ts";

const secret = `whsec_${randomBytes(32).toString("base64")}`;
const key = "ket_sk_test" as const;

const memCache = () => {
  const m = new Map<string, string>();
  return {
    m,
    get: (k: string) => m.get(k) ?? null,
    put: (k: string, v: string) => {
      m.set(k, v);
    },
  };
};

const sign = (id: string, ts: number, body: string, s = secret) =>
  `v1,${createHmac("sha256", Buffer.from(s.slice(6), "base64"))
    .update(`${id}.${ts}.${body}`)
    .digest("base64")}`;

const req = (body: unknown, o: { ts?: number; sig?: string; method?: string } = {}) => {
  const raw = JSON.stringify(body);
  const ts = o.ts ?? Math.floor(Date.now() / 1000);
  return new Request("https://edge.example.com/ket-rules", {
    method: o.method ?? "POST",
    headers: {
      "webhook-id": "wdl_1",
      "webhook-timestamp": String(ts),
      "webhook-signature": o.sig ?? sign("wdl_1", ts, raw),
    },
    ...(o.method === "GET" ? {} : { body: raw }),
  });
};

const event = (version: number, payload: unknown = { v: 1, version, flags: [] }) => ({
  type: "flags.rules_changed",
  data: {
    object: { env_id: "env_1", version, etag: `"e${version}"`, payload, payload_omitted: !payload },
  },
});

describe("handleRulesWebhook", () => {
  test("stores a signed payload where the edge client reads it", async () => {
    const cache = memCache();
    const res = await handleRulesWebhook(req(event(5)), { secret, key, cache });
    expect(res.status).toBe(204);
    const stored = JSON.parse(cache.m.get(rulesCacheKey(key)) ?? "null");
    expect(stored.etag).toBe('"e5"');
    expect(stored.payload).toEqual({ v: 1, version: 5, flags: [] });
    expect(typeof stored.at).toBe("number");
  });

  test("refuses a declared body over 1 MiB before reading it", async () => {
    const r = req(event(5));
    r.headers.set("content-length", String((1 << 20) + 1));
    const res = await handleRulesWebhook(r, { secret, key, cache: memCache() });
    expect(res.status).toBe(413);
    expect(r.bodyUsed).toBe(false);
  });

  test("rejects a bad or stale signature, and a non-POST", async () => {
    const cache = memCache();
    const other = `whsec_${randomBytes(32).toString("base64")}`;
    const body = event(5);
    const ts = Math.floor(Date.now() / 1000);
    const bad = sign("wdl_1", ts, JSON.stringify(body), other);
    expect((await handleRulesWebhook(req(body, { sig: bad }), { secret, key, cache })).status).toBe(
      401,
    );
    expect(
      (await handleRulesWebhook(req(body, { ts: ts - 3600 }), { secret, key, cache })).status,
    ).toBe(401);
    expect(
      (await handleRulesWebhook(req(body, { sig: "v1,!!notbase64" }), { secret, key, cache }))
        .status,
    ).toBe(401);
    expect(
      (await handleRulesWebhook(req(body, { method: "GET" }), { secret, key, cache })).status,
    ).toBe(405);
    expect(cache.m.size).toBe(0);
  });

  test("accepts any of several signatures (rotation)", async () => {
    const cache = memCache();
    const body = event(5);
    const ts = Math.floor(Date.now() / 1000);
    const raw = JSON.stringify(body);
    const sig = `${sign("wdl_1", ts, raw, `whsec_${randomBytes(32).toString("base64")}`)} ${sign("wdl_1", ts, raw)}`;
    expect((await handleRulesWebhook(req(body, { sig }), { secret, key, cache })).status).toBe(204);
  });

  test("an older or omitted payload is not stored; other event types are ignored", async () => {
    const cache = memCache();
    await handleRulesWebhook(req(event(7)), { secret, key, cache });
    expect((await handleRulesWebhook(req(event(6)), { secret, key, cache })).status).toBe(202);
    expect((await handleRulesWebhook(req(event(8, null)), { secret, key, cache })).status).toBe(
      202,
    );
    expect(
      (await handleRulesWebhook(req({ type: "webhook.test", data: {} }), { secret, key, cache }))
        .status,
    ).toBe(204);
    expect(JSON.parse(cache.m.get(rulesCacheKey(key)) ?? "{}").payload.version).toBe(7);
  });
});
