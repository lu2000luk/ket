import { createHmac } from "node:crypto";
import { join } from "node:path";
import { build } from "esbuild";
import { afterEach, describe, expect, test, vi } from "vitest";
import { init as edgeInit } from "../src/edge.ts";
import { init, type KetServer, mintUserToken, type ServerOptions } from "../src/node.ts";
import { deriveUuid } from "../src/util.ts";
import { frameOf, mockEdge } from "./helpers.ts";

const KEY = "ket_sk_test";
const made: KetServer[] = [];
const mk = (
  o: Partial<ServerOptions> = {},
  make: (k: typeof KEY, o: ServerOptions) => KetServer = init,
) => {
  const k = make(KEY, {
    host: "https://ket.test/",
    flushIntervalMs: 3_600_000,
    flags: false,
    ...o,
  });
  made.push(k);
  return k;
};
afterEach(async () => {
  for (const k of made.splice(0)) await k.shutdown(0);
});
const bulk = (k: KetServer, n: number) => {
  for (let i = 0; i < n; i++)
    k.capture({
      event: "bulk",
      userId: `u_${i % 3}`,
      properties: { i, text: `lorem ipsum ${i % 5} `.repeat(20) },
    });
};

// The same literal is verified by server/test/ket/user_token_golden_test.exs.
const SECRET = {
  env: "env_golden",
  kid: "kid_golden",
  secret: "ket_idsec_golden_0123456789abcdef",
};
const GOLDEN =
  "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ." +
  "eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0." +
  "VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ";

describe("users.mintToken", () => {
  test("mints the golden token, the alias too", async () => {
    const k = mk({ identitySecret: SECRET });
    const o = { now: 1_795_168_800, ttlS: 3600 };
    expect(await k.users.mintToken("user_42", o)).toBe(GOLDEN);
    expect(await k.ai.mintUserToken("user_42", o)).toBe(GOLDEN);
    expect(await mintUserToken(SECRET, "user_42", o)).toBe(GOLDEN);
  });

  test("is a plain HS256 JWS over the secret's bytes", async () => {
    const t = await mintUserToken(SECRET, "u", { now: 100 });
    const [h, p, s] = t.split(".");
    const mac = createHmac("sha256", SECRET.secret).update(`${h}.${p}`).digest("base64url");
    expect(s).toBe(mac);
    expect(JSON.parse(Buffer.from(h, "base64url").toString())).toEqual({
      alg: "HS256",
      typ: "JWT",
      kid: "kid_golden",
    });
    expect(JSON.parse(Buffer.from(p, "base64url").toString())).toEqual({
      sub: "u",
      env: "env_golden",
      iat: 100,
      exp: 100 + 86_400,
      kid: "kid_golden",
    });
  });

  test("rejects a bad ttl or user id, and needs a secret", async () => {
    await expect(mintUserToken(SECRET, "u", { ttlS: 7 * 86_400 + 1 })).rejects.toThrow(RangeError);
    await expect(mintUserToken(SECRET, "u", { ttlS: 0 })).rejects.toThrow(RangeError);
    await expect(mintUserToken(SECRET, "")).rejects.toThrow(TypeError);
    await expect(mintUserToken(SECRET, "x".repeat(201))).rejects.toThrow(TypeError);
    await expect(mk().users.mintToken("u")).rejects.toThrow(/identitySecret/);
  });
});

describe("server client", () => {
  test("needs a server key and a host", () => {
    expect(() => init("ket_pk_x" as `ket_sk_${string}`, { host: "https://h" })).toThrow();
    expect(() => init(KEY, { host: "" })).toThrow();
  });

  test("capture, identify, alias and group decode to the expected events", async () => {
    const edge = mockEdge();
    const k = mk();
    const ses = "019a9f3c-0000-7000-8000-000000000001";
    k.capture({
      event: "order_paid",
      distinctId: "u_1",
      properties: { total: 42.5 },
      timestamp: new Date(1795168800000),
      groups: { company: "acme" },
      sessionId: ses,
      set: { plan: "pro" },
    });
    k.identify({ userId: "u_1", anonymousId: "anon_1", set: { name: "Ada" }, setOnce: { a: 1 } });
    k.alias({ userId: "u_2", previousId: "u_1" });
    k.group({
      userId: "u_1",
      groupType: "company",
      groupKey: "acme",
      properties: { tier: "gold" },
    });
    k.capture({ event: "no_id" }); // dropped: no distinct id
    await k.flush();

    const [r] = edge.batches();
    expect(r.url).toBe("https://ket.test/i/v1/batch");
    expect(r.headers.authorization).toBe(`Bearer ${KEY}`);
    expect(r.headers["content-type"]).toBe("application/vnd.ket.kpk");
    const d = frameOf(r);
    expect(d.events.map((e) => e.event)).toEqual([
      "order_paid",
      "$identify",
      "$create_alias",
      "$groupidentify",
    ]);
    const [e0, e1, e2, e3] = d.events;
    expect(e0).toMatchObject({
      ts: 1795168800000,
      app_user_id: "u_1",
      anonymous_id: null,
      session_id: ses,
      set: { plan: "pro" },
      groups: [["company", "acme"]],
    });
    expect(e0.properties).toMatchObject({ total: 42.5, $lib: "ket-node", $lib_version: "0.1.0" });
    expect(e1).toMatchObject({
      app_user_id: "u_1",
      anonymous_id: "anon_1",
      set: { name: "Ada" },
      set_once: { a: 1 },
    });
    expect(e2.app_user_id).toBe("u_2");
    expect(e2.properties).toMatchObject({ $previous_id: "u_1" });
    expect(e3.properties).toMatchObject({ $group_type: "company", $group_key: "acme" });
    expect(e3.set).toEqual({ tier: "gold" });
    expect(d.sdk_stats).toMatchObject({ dropped: 1 });
  });

  test("node compresses with zstd (codec 3), edge with deflate-raw (codec 1)", async () => {
    const edge = mockEdge();
    const n = mk();
    const e = mk({}, edgeInit);
    bulk(n, 60);
    await n.flush();
    bulk(e, 60);
    await e.flush();
    const [a, b] = edge.batches();
    expect((a.body as Uint8Array)[4]).toBe(3);
    expect((b.body as Uint8Array)[4]).toBe(1);
    expect(frameOf(a).events).toHaveLength(60);
    expect(frameOf(b).events[0].properties.$lib).toBe("ket-edge");
  });

  test("reaching flushAt sends without waiting for the interval", async () => {
    const edge = mockEdge();
    const k = mk({ flushAt: 2 });
    bulk(k, 5);
    await k.flush();
    expect(edge.kpk().map((d) => d.events.length)).toEqual([2, 3]);
  });

  test("retries a 503 after Retry-After with the same batch, RETRY set", async () => {
    vi.spyOn(Math, "random").mockReturnValue(0);
    const edge = mockEdge((_r, n) =>
      n === 1 ? { status: 503, headers: { "retry-after": "0" } } : undefined,
    );
    const k = mk();
    bulk(k, 3);
    await k.flush();
    const [a, b] = edge.kpk();
    expect(b.batch_id).toBe(a.batch_id);
    expect([a.retry, b.retry]).toEqual([false, true]);
    expect(b.events).toEqual(a.events);
  });

  test("a hung request times out and is retried", async () => {
    vi.spyOn(Math, "random").mockReturnValue(0);
    let calls = 0;
    vi.stubGlobal("fetch", (_u: string, i: RequestInit) => {
      if (++calls > 1) return Promise.resolve(new Response("{}"));
      return new Promise((_res, rej) =>
        i.signal?.addEventListener("abort", () => rej(new Error("aborted"))),
      );
    });
    const k = mk({ timeoutMs: 20 });
    bulk(k, 1);
    await k.flush();
    expect(calls).toBe(2);
  });

  test("413 splits with new batch ids and explicit derived uuids", async () => {
    const edge = mockEdge((_r, n) => (n === 1 ? { status: 413 } : undefined));
    const k = mk();
    bulk(k, 4);
    await k.flush();
    const [orig, a, b] = edge.kpk();
    expect(a.events.length + b.events.length).toBe(4);
    expect(a.batch_id).not.toBe(orig.batch_id);
    expect([...a.events, ...b.events].map((e) => e.uuid)).toEqual(
      orig.events.map((e, i) => deriveUuid(e.ts, orig.batch_id, i)),
    );
  });

  test("415 re-encodes as codec 0 with the same batch id", async () => {
    const edge = mockEdge((_r, n) => (n === 1 ? { status: 415 } : undefined));
    const k = mk();
    bulk(k, 60);
    await k.flush();
    const [a, b] = edge.batches();
    expect((a.body as Uint8Array)[4]).toBe(3);
    expect((b.body as Uint8Array)[4]).toBe(0);
    expect(frameOf(b).batch_id).toBe(frameOf(a).batch_id);
  });

  test("401 pauses sending; a 400 drops the batch and counts it", async () => {
    const edge = mockEdge((_r, n) => (n === 1 ? { status: 400 } : undefined));
    const k = mk();
    bulk(k, 2);
    await k.flush();
    bulk(k, 1);
    await k.flush();
    expect(edge.kpk()[1].sdk_stats).toMatchObject({ dropped: 2 });

    const paused = mockEdge(() => ({ status: 401 }));
    const p = mk();
    bulk(p, 1);
    await p.flush();
    bulk(p, 1);
    await p.flush();
    expect(paused.batches()).toHaveLength(1);
  });

  test("memory is bounded: the oldest events are dropped and counted", async () => {
    const edge = mockEdge();
    const k = mk({ maxQueue: 3 });
    bulk(k, 5);
    await k.flush();
    const [d] = edge.kpk();
    expect(d.events.map((e) => e.properties.i)).toEqual([2, 3, 4]);
    expect(d.sdk_stats).toMatchObject({ dropped: 2, queue_len: 3 });
  });

  test("beforeSend can redact or drop", async () => {
    const edge = mockEdge();
    const k = mk({
      beforeSend: (e) => (e.event === "secret" ? null : { ...e, properties: { ok: true } }),
    });
    k.capture({ event: "secret", userId: "u" });
    k.capture({ event: "kept", userId: "u", properties: { pw: "x" } });
    await k.flush();
    const [d] = edge.kpk();
    expect(d.events.map((e) => e.event)).toEqual(["kept"]);
    expect(d.events[0].properties).toMatchObject({ ok: true });
    expect(d.events[0].properties.pw).toBeUndefined();
  });

  test("shutdown drains, waiting out a backoff, then refuses events", async () => {
    vi.spyOn(Math, "random").mockReturnValue(0);
    const edge = mockEdge((_r, n) =>
      n === 1 ? { status: 429, headers: { "retry-after": "0.05" } } : undefined,
    );
    const k = init(KEY, { host: "https://ket.test", flushIntervalMs: 3_600_000 });
    bulk(k, 3);
    await k.shutdown();
    expect(edge.batches()).toHaveLength(2);
    bulk(k, 1);
    await k.flush();
    expect(edge.batches()).toHaveLength(2);
  });
});

test("the edge build imports no node: modules", async () => {
  const r = await build({
    entryPoints: [join(import.meta.dirname, "..", "src", "edge.ts")],
    bundle: true,
    write: false,
    platform: "neutral",
    external: ["@ket/wire"],
    // bundled from source, so its imports are checked too
    alias: {
      "@ket/flags-core": join(import.meta.dirname, "..", "..", "flags-core", "src", "index.ts"),
    },
    logLevel: "silent",
  });
  expect(r.errors).toEqual([]);
});
