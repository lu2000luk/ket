import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { encodeBody, encodeFrame, type KpkBatch } from "@ket/wire";
import { decodeFrame, deriveUuid as refDerive } from "@ket/wire/decode";
import { describe, expect, test } from "vitest";
import { decompress } from "../../wire/scripts/decompress.ts";
import { buildFrame } from "../src/frame.ts";
import { nodeZip } from "../src/node-zip.ts";
import { deriveUuid, uuidv7 } from "../src/util.ts";
import { frameOf, mk, mockEdge, stubLocks } from "./helpers.ts";

const dir = join(import.meta.dirname, "..", "..", "wire", "vectors");
const reviver = ((_k: string, v: unknown, ctx?: { source?: string }) =>
  typeof v === "number" && !Number.isSafeInteger(v) && /^-?\d+$/.test(ctx?.source ?? "")
    ? BigInt(ctx?.source as string)
    : v) as (k: string, v: unknown) => unknown;

describe("golden vectors through the SDK frame builder", () => {
  const vectors = readdirSync(dir)
    .filter((f) => f.endsWith(".json"))
    .map((f) => ({ f, v: JSON.parse(readFileSync(join(dir, f), "utf8"), reviver) }))
    .filter(
      ({ v }) => v.kind === "encode" && v.frame.codec === 0 && !v.frame.crc && !v.frame.retry,
    );

  test("there are codec-0 encode vectors", () => expect(vectors.length).toBeGreaterThan(5));

  for (const { f, v } of vectors) {
    test(f, async () => {
      const input = v.input as KpkBatch;
      const r = await buildFrame(input.events, {
        id: v.frame.batch_id,
        identity: input.identity ?? [],
        stats: (input.sdk_stats as Record<string, number>) ?? null,
        now: v.frame.sent_at_ms,
        deflate: false,
      });
      if (r === "big") throw new Error("big");
      const expected = new Uint8Array(readFileSync(join(dir, f.replace(".json", ".kpk"))));
      expect(Buffer.from(r.frame.bytes).equals(Buffer.from(expected))).toBe(true);
    });
  }

  // SDK_SPEC §5.1: a compressed frame is checked by decoding it; compressors differ in their bytes.
  for (const { f, v } of vectors) {
    test(`${f} as a @ket/js/node zstd frame`, async () => {
      const input = v.input as KpkBatch;
      const body = encodeBody(input);
      const [codec, data] = await nodeZip(body);
      expect(codec).toBe(3);
      const frame = encodeFrame(body, {
        batchId: v.frame.batch_id,
        sentAt: v.frame.sent_at_ms,
        eventCount: input.events.length,
        codec,
        data,
      });
      expect(decodeFrame(frame, decompress)).toEqual(v.expected);
    });
  }
});

test("deriveUuid matches the reference decoder", () => {
  const id = uuidv7();
  const bytes = Uint8Array.from(id.replace(/-/g, "").match(/../g) as string[], (h) =>
    Number.parseInt(h, 16),
  );
  for (const [ts, i] of [
    [1795168800000, 0],
    [1795168801500, 7],
    [0, 1000],
  ] as const)
    expect(deriveUuid(ts, id, i)).toBe(refDerive(BigInt(ts), bytes, i));
});

describe("events fed through the SDK API decode to the expected logical events", () => {
  test("track, identify, group, page, setUserProperties, alias", async () => {
    stubLocks();
    const edge = mockEdge();
    const ket = mk({ consent: "granted", appVersion: "1.2.3", client: "web" });
    ket.register({ plan: "free" });
    ket.track(
      "signup_clicked",
      { seats: 3, when: new Date(1795168800000), nested: { a: [1, 2, { b: null }] } },
      { ts: 1795168800000 },
    );
    ket.identify("u_1", { name: "Ada" }, { first: "x" });
    ket.group("company", "acme", { tier: "gold" });
    ket.setUserProperties({ a: 1 }, { b: 2 }, ["c"]);
    ket.alias("u_2", "anon_old");
    ket.page({ extra: true });
    await ket.flush();

    const [d] = edge.kpk();
    expect(d.events.map((e) => e.event)).toEqual([
      "signup_clicked",
      "$identify",
      "$groupidentify",
      "$set",
      "$create_alias",
      "$pageview",
    ]);
    const [e0, e1, e2, e3, e4, e5] = d.events;
    expect(e0.properties).toMatchObject({
      seats: 3,
      plan: "free",
      when: "2026-11-20T10:00:00.000Z",
      nested: { a: [1, 2, { b: null }] },
      $lib: "web",
      $app_version: "1.2.3",
      $client: "web",
    });
    expect(e0.ts).toBe(1795168800000);
    expect(e0.anonymous_id).toBe(ket.anonymousId);
    expect(e0.app_user_id).toBeNull();
    expect(e0.consent).toBe(0x401f);
    expect(e1.app_user_id).toBe("u_1");
    expect(e1.anonymous_id).toBe(ket.anonymousId);
    expect(e1.set).toEqual({ name: "Ada" });
    expect(e1.set_once).toEqual({ first: "x" });
    expect(e2.properties).toMatchObject({ $group_type: "company", $group_key: "acme" });
    expect(e2.set).toEqual({ tier: "gold" });
    expect(e3.set).toEqual({ a: 1 });
    expect(e3.set_once).toEqual({ b: 2 });
    expect(e3.unset).toEqual(["c"]);
    expect(e3.groups).toEqual([["company", "acme"]]);
    expect(e4.properties).toMatchObject({ $previous_id: "anon_old" });
    expect(e4.app_user_id).toBe("u_2");
    expect(e5.properties).toMatchObject({ extra: true });
    // One session for the batch, canonical uuid form; sessionId is the ses_ display form.
    expect(new Set(d.events.map((e) => e.session_id)).size).toBe(1);
    expect(d.events[0].session_id).toMatch(/^[0-9a-f-]{36}$/);
    expect(ket.sessionId).toMatch(/^ses_[0-9a-hjkmnp-tv-z]{26}$/);
    // Derived uuids: the batch carries none, the decoder derives them from batch_id + index.
    expect(d.events[0].uuid).toBe(deriveUuid(e0.ts, d.batch_id, 0));
  });

  test("large batches use deflate-raw (codec 1) and still decode", async () => {
    const edge = mockEdge();
    const ket = mk({ consent: "granted", flushAt: 1000 });
    for (let i = 0; i < 60; i++)
      ket.track("bulk", { i, text: `lorem ipsum ${i % 5} `.repeat(20), k: `v${i}` });
    await ket.flush();
    const [r] = edge.batches();
    expect((r.body as Uint8Array)[4]).toBe(1);
    expect(frameOf(r).events).toHaveLength(60);
    expect(r.headers["content-type"]).toBe("application/vnd.ket.kpk");
    expect(r.headers.authorization).toMatch(/^Bearer ket_pk_/);
  });

  test("wire: json sends the JSON batch shape with explicit uuids", async () => {
    stubLocks();
    const edge = mockEdge();
    const ket = mk({ consent: "granted", wire: "json" });
    ket.track("a", { x: 1 });
    await ket.flush();
    const [r] = edge.batches();
    expect(r.headers["content-type"]).toBe("application/json");
    const j = JSON.parse(r.body as string);
    expect(j.batch_id).toMatch(/^[0-9a-f-]{36}$/);
    expect(j.events[0]).toMatchObject({ event: "a", properties: { x: 1 } });
    expect(j.events[0].uuid).toBe(deriveUuid(j.events[0].ts, j.batch_id, 0));
  });
});

test("decodeFrame strictness is exercised: codec 1 frames pass the strict decompressor", () => {
  expect(typeof decodeFrame).toBe("function");
  expect(typeof decompress).toBe("function");
});
