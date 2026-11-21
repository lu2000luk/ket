// Golden vector conformance (SDK_SPEC.md §5): the encoder reproduces every encode vector byte for
// byte, the reference decoder yields every `expected` and every `error`.
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { decompress } from "../scripts/decompress.ts";
import { decodeFrame, KpkError } from "../src/decode.ts";
import {
  type Codec,
  crc32c,
  encodeBody,
  encodeFrame,
  type KpkBatch,
  type KpkEvent,
  markRetry,
} from "../src/index.ts";

const dir = join(import.meta.dirname, "..", "vectors");

/** Integer literals outside the safe range parse as bigint (i64 values in the vectors). */
const reviver = ((_k: string, v: unknown, ctx?: { source?: string }) =>
  typeof v === "number" && !Number.isSafeInteger(v) && /^-?\d+$/.test(ctx?.source ?? "")
    ? BigInt(ctx?.source as string)
    : v) as (k: string, v: unknown) => unknown;

interface Vector {
  name: string;
  kind: "encode" | "decode" | "reject";
  frame?: { codec: Codec; batch_id: string; sent_at_ms: number; crc: boolean; retry: boolean };
  input?: KpkBatch;
  expected?: unknown;
  error?: string;
}

/** JSON-path projection of a value (JSON.stringify semantics, depth cap 8). */
const project = (v: unknown, depth = 0): unknown => {
  if (v !== null && typeof v === "object" && typeof (v as Date).toJSON === "function")
    v = (v as Date).toJSON();
  if (typeof v === "number" && !Number.isFinite(v)) return null;
  if (v === null || typeof v !== "object") return v;
  if (depth >= 8) return JSON.stringify(v);
  if (Array.isArray(v)) return v.map((x) => project(x, depth + 1) ?? null);
  return Object.fromEntries(
    Object.entries(v)
      .filter(([, x]) => x !== undefined)
      .map(([k, x]) => [k, project(x, depth + 1)]),
  );
};
const top = (m: object | null | undefined) =>
  m == null ? null : Object.fromEntries(Object.entries(m).map(([k, x]) => [k, project(x)]));

const files = readdirSync(dir).filter((f) => f.endsWith(".json"));

test("there are vectors of every kind", () => {
  const kinds = new Set(files.map((f) => JSON.parse(readFileSync(join(dir, f), "utf8")).kind));
  assert.deepEqual([...kinds].sort(), ["decode", "encode", "reject"]);
});

for (const file of files) {
  const v: Vector = JSON.parse(readFileSync(join(dir, file), "utf8"), reviver);
  const kpk = new Uint8Array(readFileSync(join(dir, file.replace(/\.json$/, ".kpk"))));

  test(`${v.name} (${v.kind})`, () => {
    if (v.kind === "reject") {
      assert.throws(
        () => decodeFrame(kpk, decompress),
        (e) => e instanceof KpkError && e.code === v.error,
      );
      return;
    }
    const decoded = decodeFrame(kpk, decompress);
    assert.deepEqual(decoded, v.expected);
    if (v.kind !== "encode" || !v.frame || !v.input) return;

    const f = v.frame;
    const body = encodeBody(v.input);
    const header = f.crc ? 40 : 36;
    const data = kpk.subarray(header);
    if (f.codec !== 0)
      assert.deepEqual(new Uint8Array(decompress(f.codec, data, body.length)), body);
    const frame = encodeFrame(body, {
      batchId: f.batch_id,
      sentAt: f.sent_at_ms,
      eventCount: v.input.events.length,
      codec: f.codec,
      data: f.codec === 0 ? undefined : data,
      crc: f.crc,
      retry: f.retry,
    });
    assert.deepEqual(frame, kpk, "byte-identical frame");

    // Independent of the decoder: the logical events equal the input's JSON projection.
    const kept = v.input.events.filter(
      (e: KpkEvent) => e.anonymous_id != null || e.app_user_id != null,
    );
    assert.equal(decoded.events.length, kept.length);
    kept.forEach((e, i) => {
      const d = decoded.events[i];
      assert.deepEqual(
        [d.event, d.ts, d.anonymous_id, d.app_user_id, d.session_id, d.consent],
        [
          e.event,
          e.ts,
          e.anonymous_id ?? null,
          e.app_user_id ?? null,
          e.session_id ?? null,
          e.consent ?? 0,
        ],
      );
      if (e.uuid) assert.equal(d.uuid, e.uuid);
      assert.deepEqual(d.properties, { ...top(e.context), ...top(e.properties) });
      assert.deepEqual([d.set, d.set_once], [top(e.set), top(e.set_once)]);
      assert.deepEqual([d.unset, d.groups], [e.unset ?? [], Object.entries(e.groups ?? {})]);
    });
  });
}

test("markRetry patches sent_at and the RETRY flag in place", () => {
  const body = encodeBody({ events: [{ event: "e", ts: 1, anonymous_id: "a" }] });
  const frame = encodeFrame(body, {
    batchId: "019aa0f1-2c3d-7a11-9b22-334455667788",
    sentAt: 5,
    eventCount: 1,
  });
  markRetry(frame, 2 ** 40 + 7);
  const d = decodeFrame(frame);
  assert.deepEqual([d.retry, d.sent_at_ms], [true, 2 ** 40 + 7]);
});

test("crc32c check value", () => {
  assert.equal(crc32c(new TextEncoder().encode("123456789")), 0xe3069283);
});

test("the encoder rejects what it cannot frame", () => {
  const body = encodeBody({ events: [{ event: "e", ts: 1, anonymous_id: "a" }] });
  const opts = { batchId: "019aa0f1-2c3d-7a11-9b22-334455667788", sentAt: 1 };
  assert.throws(() => encodeFrame(body, { ...opts, eventCount: 0 }), RangeError);
  assert.throws(() => encodeFrame(body, { ...opts, eventCount: 1001 }), RangeError);
  assert.throws(() => encodeFrame(body, { ...opts, batchId: "nope", eventCount: 1 }), TypeError);
  assert.throws(() => encodeBody({ events: [{ event: "e", ts: 1.5 }] }), RangeError);
  assert.throws(
    () => encodeBody({ events: [{ event: "e", ts: 1, properties: { n: 2n ** 63n } }] }),
    RangeError,
  );
});

test("encodeFrame refuses a codec without compressed data, or a bad codec", () => {
  const body = encodeBody({ events: [{ event: "e", ts: 1, anonymous_id: "a" }] });
  const opts = { batchId: "019aa0f1-2c3d-7a11-9b22-334455667788", sentAt: 1, eventCount: 1 };
  assert.throws(() => encodeFrame(body, { ...opts, codec: 1 }), TypeError);
  assert.throws(() => encodeFrame(body, { ...opts, codec: 4 as Codec, data: body }), RangeError);
  // Codec 0 sends the body itself.
  const frame = encodeFrame(body, { ...opts, data: new Uint8Array(3) });
  assert.equal(frame.length, 36 + body.length);
});

test("encodeBody drops what it cannot encode instead of throwing, and counts it", () => {
  const cyclic: Record<string, unknown> = { a: 1 };
  cyclic.self = cyclic;
  const deep = (n: number): unknown => (n === 0 ? { big: 1n } : { x: deep(n - 1) });
  const report = { dropped_values: 0 };
  const body = encodeBody(
    {
      events: [
        {
          event: "e",
          ts: 1,
          anonymous_id: "a",
          properties: {
            ok: 1,
            cyclic,
            deep: deep(9),
            thrower: {
              toJSON() {
                throw new Error("nope");
              },
            },
          },
        },
      ],
    },
    report,
  );
  assert.ok(report.dropped_values >= 3);
  const d = decodeFrame(
    encodeFrame(body, {
      batchId: "019aa0f1-2c3d-7a11-9b22-334455667788",
      sentAt: 1,
      eventCount: 1,
    }),
  );
  assert.equal(d.events[0].properties.ok, 1);
  assert.equal("thrower" in d.events[0].properties, false);
});

test("canonical details: -0 is int 0, lone surrogates become U+FFFD, equal keys collapse", () => {
  const props = { z: -0, s: "a\ud800b", ["k\ud800"]: 1, ["k�"]: 2 };
  const body = encodeBody({
    events: [{ event: "e\udc00", ts: 1, anonymous_id: "a", properties: props }],
  });
  const frame = encodeFrame(body, {
    batchId: "019aa0f1-2c3d-7a11-9b22-334455667788",
    sentAt: 1,
    eventCount: 1,
  });
  const e = decodeFrame(frame).events[0];
  assert.equal(Object.is(e.properties.z, 0), true);
  assert.deepEqual(e.properties, { z: 0, s: "a�b", "k�": 1 });
  assert.equal(e.event, "e�");
});
