// Regenerates packages/wire/vectors (SDK_SPEC.md §5): `node scripts/gen_vectors.ts`.
// Encode vectors come from the canonical encoder; decode and reject vectors are built by hand
// below. Every `expected` is the reference decoder's output, so review the JSON diff.
import { mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { deflateRawSync, gzipSync, zstdCompressSync } from "node:zlib";
import { decodeFrame, KpkError } from "../src/decode.ts";
import { type Codec, encodeBody, encodeFrame, type KpkBatch, type KpkEvent } from "../src/index.ts";
import { decompress } from "./decompress.ts";

const dir = join(import.meta.dirname, "..", "vectors");
const te = new TextEncoder();
const BATCH = "019aa0f1-2c3d-7a11-9b22-334455667788";
const SENT = 1795168805250;
const T0 = 1795168800000;
const SESSION = "019aa0f1-2c3d-7e4f-8a5b-6c7d8e9fa0b1";
const ANON = "019aa0f1-2c3d-7e4f-8a5b-6c7d8e9fa0b2";

const rawJSON = (JSON as unknown as { rawJSON(s: string): unknown }).rawJSON;
const stringify = (v: unknown) =>
  `${JSON.stringify(v, (_, x) => (typeof x === "bigint" ? rawJSON(x.toString()) : x), 2)}\n`;

const out = new Map<string, [object, Uint8Array]>();
const add = (name: string, json: object, kpk: Uint8Array) => {
  if (out.has(name)) throw new Error(`duplicate vector ${name}`);
  out.set(name, [{ name, ...json }, kpk]);
};

// --- encode vectors: canonical encoder output ---------------------------------------------

interface FrameIn {
  codec?: 0 | 1 | 2 | 3;
  batch_id?: string;
  sent_at_ms?: number;
  crc?: boolean;
  retry?: boolean;
}

function encode(name: string, description: string, input: KpkBatch, f: FrameIn = {}) {
  const frame = { codec: 0, batch_id: BATCH, sent_at_ms: SENT, crc: false, retry: false, ...f };
  const body = encodeBody(input);
  const data =
    frame.codec === 1
      ? deflateRawSync(body, { level: 6 })
      : frame.codec === 2
        ? gzipSync(body, { level: 6 })
        : frame.codec === 3
          ? zstdCompressSync(body)
          : body;
  const kpk = encodeFrame(body, {
    batchId: frame.batch_id,
    sentAt: frame.sent_at_ms,
    eventCount: input.events.length,
    codec: frame.codec as Codec,
    data,
    crc: frame.crc,
    retry: frame.retry,
  });
  const expected = decodeFrame(kpk, decompress);
  add(name, { description, kind: "encode", frame, input, expected }, kpk);
}

const anonEvent = (event: string, dt: number, properties: Record<string, unknown>): KpkEvent => ({
  event,
  ts: T0 + dt,
  anonymous_id: "anon_7f3a",
  session_id: SESSION,
  context: { $os: "macOS", $lib: "web" },
  consent: 0x4001,
  properties,
});

encode("0001-basic", "02 §4.11: a pageview and a custom event, one context, one session", {
  events: [
    anonEvent("$pageview", 0, { $current_url: "https://ket.dev/pricing" }),
    anonEvent("signup_clicked", 1500, { plan: "pro", seats: 3 }),
  ],
});

encode(
  "0002-identity",
  "0x81 IDENTITY: a token for the identified user; the anonymous-only event stays unverified",
  {
    events: [
      { ...anonEvent("$pageview", 0, { $current_url: "https://ket.dev/" }) },
      {
        ...anonEvent("$identify", 10, {}),
        app_user_id: "user_4821",
        set: { email: "ada@example.com", plan: "pro" },
        set_once: { first_seen: "2026-11-19T10:00:00.000Z" },
      },
      { ...anonEvent("report_viewed", 20, { report: "funnel" }), app_user_id: "user_4821" },
    ],
    identity: [
      { app_user_id: "user_4821", token: "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyXzQ4MjEifQ.c2ln" },
    ],
  },
);

encode(
  "0003-consent-midbatch",
  "Per-event consent: granted, opted out mid-batch, no state, everything granted, cookieless",
  {
    events: [0x4001, 0x4000, 0x0000, 0x401f, 0xc001].map((consent, i) => ({
      ...anonEvent("tick", i * 100, { n: i }),
      consent,
    })),
  },
);

const pages = ["/", "/pricing", "/docs/quickstart", "/signup"];
const web = (n: number): KpkBatch => ({
  events: Array.from({ length: n }, (_, i): KpkEvent => {
    const url = `https://ket.dev${pages[i % pages.length]}`;
    const base = {
      ts: T0 + i * 1250,
      anonymous_id: ANON,
      app_user_id: i >= n / 2 ? "user_4821" : null,
      session_id: SESSION,
      consent: 0x4001,
      context: {
        $os: "Mac OS X",
        $os_version: "15.1.0",
        $browser: "Chrome",
        $browser_version: 131,
        $screen_width: 1728,
        $lib: "web",
        $lib_version: "1.0.0",
        $timezone: "Europe/Rome",
      },
    };
    if (i % 3 === 0)
      return {
        ...base,
        event: "$pageview",
        properties: { $current_url: url, $title: `Page ${i % 4}` },
      };
    if (i % 3 === 1)
      return {
        ...base,
        event: "$autocapture",
        properties: {
          $event_type: "click",
          $el_text: "Start free",
          $elements_chain:
            'button.btn.btn-primary:nth-child(1)attr__class="btn btn-primary";div.hero;body',
          $current_url: url,
        },
      };
    return {
      ...base,
      event: "add_to_cart",
      properties: { sku: `KET-${i}`, price: 49.5 * i, qty: i },
    };
  }),
});

encode("0004-deflate-raw", "A 12-event web batch, codec 1 (deflate-raw, RFC 1951)", web(12), {
  codec: 1,
});
encode("0005-gzip", "The 0004 batch, codec 2 (gzip, RFC 1952)", web(12), { codec: 2 });
encode("0006-zstd", "The 0004 batch, codec 3 (zstd, RFC 8878)", web(12), { codec: 3 });

const deep = (n: number): unknown => (n === 0 ? "leaf" : [deep(n - 1)]);
encode("0007-value-types", "Every value type, typed fields and extra, all optional event fields", {
  events: [
    {
      event: "everything",
      ts: T0,
      uuid: "019aa0f1-2c3d-7000-8000-0000000000aa",
      app_user_id: 'user "quoted"\n',
      consent: 0x8000,
      properties: {
        null_value: null,
        f: false,
        t: true,
        zero: 0,
        neg_zero: -0,
        small: -3,
        big: 9007199254740991,
        i64_min: -9223372036854775808n,
        i64_max: 9223372036854775807n,
        float: 0.1,
        tiny: -2.5e-300,
        huge: 1.7976931348623157e308,
        str: 'tab\there \\ "quote" \u0001',
        unicode: "é 日本 🦀",
        empty: "",
        inline: "x".repeat(257),
        inline_multibyte: "é".repeat(129),
        at: "2026-11-20T10:00:00.123Z",
        not_a_date: "2026-02-30T00:00:00.000Z",
        before_epoch: "1969-12-31T23:59:59.999Z",
        uuid: "019aa0f1-2c3d-7e4f-8a5b-6c7d8e9fa0b1",
        uuid_upper: "019AA0F1-2C3D-7E4F-8A5B-6C7D8E9FA0B1",
        list: [1, "two", [3.5, null], { k: true }, []],
        obj: { nested: { deep: ["2026-11-20T10:00:00.123Z"] }, empty: {} },
        depth8: deep(8),
        depth9: deep(9),
      },
      set: { plan: "team", seats: 5 },
      set_once: { first: "2026-11-20T10:00:00.123Z" },
      unset: ["old", "older"],
      groups: { company: "acme", team: "core" },
    },
  ],
});

encode(
  "0008-string-reuse",
  "Shared names, keys, values, uuids and contexts; one name with several schemas (key sets, types)",
  {
    events: [
      {
        ...anonEvent("$pageview", 0, {
          $current_url: "https://ket.dev/",
          $referrer: "https://ket.dev/",
        }),
      },
      { ...anonEvent("$pageview", 1, { $current_url: "https://ket.dev/" }) },
      {
        ...anonEvent("$pageview", 2, {
          $current_url: "https://ket.dev/",
          $referrer: "https://ket.dev/",
        }),
      },
      { ...anonEvent("price", 3, { amount: 49 }) },
      { ...anonEvent("price", 4, { amount: 49.5 }) },
      { ...anonEvent("price", 5, { amount: "49" }) },
      { ...anonEvent("price", 6, { amount: 49 }), context: { $os: "iOS", $lib: "web" } },
      { ...anonEvent("price", 7, { amount: null }), context: { $lib: "web", $os: "macOS" } },
      { ...anonEvent("ctx_shadowed", 8, { $os: "override" }) },
    ],
  },
);

encode(
  "0014-int-extremes",
  "Safe-integer extremes around 2^51 and 2^53: zigzag must not lose precision (-(2^52+1) once decoded as +2^52)",
  {
    events: [
      {
        event: "ints",
        ts: T0,
        anonymous_id: "a",
        properties: {
          min_safe: -(2 ** 53) + 1,
          max_safe: 2 ** 53 - 1,
          neg_2_52_1: -(2 ** 52) - 1,
          pos_2_52_1: 2 ** 52 + 1,
          neg_2_51: -(2 ** 51),
          neg_2_51_1: -(2 ** 51) - 1,
          pos_2_51_1: 2 ** 51 + 1,
          neg_1: -1,
        },
      },
    ],
  },
);

encode("0009-crc-retry", "CRC and RETRY flags: a resend with a checksum", web(2), {
  crc: true,
  retry: true,
  sent_at_ms: SENT + 60_000,
});

encode("0010-explicit-uuids", "Mobile style: every event carries an explicit uuid (HAS_UUID)", {
  events: [0, 1, 2].map((i) => ({
    event: "$screen",
    ts: T0 + i * 1000,
    uuid: `019aa0f1-2c3d-7${i}00-8000-00000000000${i}`,
    anonymous_id: "anon_7f3a",
    session_id: SESSION,
    consent: 0x4001,
    properties: { $screen_name: i % 2 ? "Settings" : "Home" },
  })),
});

encode(
  "0011-schema-overflow",
  "65 properties spill the 65th to extra; past 64 schemas, events use a zero-field schema",
  {
    events: [
      {
        event: "wide",
        ts: T0,
        anonymous_id: "a",
        properties: Object.fromEntries(Array.from({ length: 65 }, (_, i) => [`p${i}`, i])),
      },
      ...Array.from({ length: 66 }, (_, i) => ({
        event: `e${i % 65}`,
        ts: T0 + i,
        anonymous_id: "a",
        properties: { k: i },
      })),
    ],
  },
);

encode("0012-sdk-stats", "0x80 SDK_STATS next to an event", {
  events: [anonEvent("ping", 0, {})],
  sdk_stats: { dropped: 3, queue_len: 120, retries: 7, oldest_ms: 86_400_000 },
});

encode(
  "0013-missing-distinct-id",
  "An event with neither anonymous_id nor app_user_id is skipped with a warning; the next keeps index 1 for its uuid",
  {
    events: [
      { event: "orphan", ts: T0, properties: {} },
      { event: "kept", ts: T0 + 1, anonymous_id: "a", properties: {} },
    ],
  },
);

// --- hand-built frames ----------------------------------------------------------------------

type Bytes = number[];
const uv = (n: number | bigint): Bytes => {
  let z = BigInt(n);
  const o: Bytes = [];
  while (z > 127n) {
    o.push(Number(z & 127n) | 128);
    z >>= 7n;
  }
  o.push(Number(z));
  return o;
};
const sv = (n: number | bigint) => {
  const z = BigInt(n);
  return uv(z < 0n ? -2n * z - 1n : 2n * z);
};
const le = (n: number | bigint, size: number): Bytes =>
  Array.from({ length: size }, (_, i) => Number((BigInt(n) >> BigInt(8 * i)) & 255n));
const f64 = (x: number): Bytes => {
  const v = new DataView(new ArrayBuffer(8));
  v.setFloat64(0, x, true);
  return [...new Uint8Array(v.buffer)];
};
const sec = (type: number, payload: Bytes): Bytes => [type, ...uv(payload.length), ...payload];
const lp = (s: string): Bytes => {
  const b = te.encode(s);
  return [...uv(b.length), ...b];
};
const strings = (...list: string[]) => sec(0x01, [...uv(list.length), ...list.flatMap(lp)]);
const body = (...sections: Bytes[]): Bytes => [...le(1000, 8), ...sections.flat()];
const hexBytes = (h: string): Bytes => h.match(/[0-9a-f]{2}/g)?.map((x) => parseInt(x, 16)) ?? [];

interface Hdr {
  count?: number;
  codec?: number;
  flags?: number;
  bodyLen?: number;
  version?: number;
  crc?: number;
}
const frame = (b: Bytes | Uint8Array, h: Hdr = {}, data: Bytes | Uint8Array = b): Uint8Array =>
  Uint8Array.from([
    0x4b,
    0x50,
    0x4b,
    h.version ?? 1,
    h.codec ?? 0,
    h.flags ?? 0,
    ...le(h.count ?? 1, 2),
    ...hexBytes(BATCH.replace(/-/g, "")),
    ...le(SENT, 8),
    ...le(h.bodyLen ?? b.length, 4),
    ...(h.crc === undefined ? [] : le(h.crc, 4)),
    ...data,
  ]);

function decode(name: string, description: string, kpk: Uint8Array) {
  add(name, { description, kind: "decode", expected: decodeFrame(kpk, decompress) }, kpk);
}

function reject(name: string, description: string, error: string, kpk: Uint8Array) {
  try {
    decodeFrame(kpk, decompress);
  } catch (e) {
    if (e instanceof KpkError && e.code === error) {
      add(name, { description, kind: "reject", error }, kpk);
      return;
    }
    throw new Error(`${name}: expected ${error}, got ${e}`);
  }
  throw new Error(`${name}: expected ${error}, decoded`);
}

// 02 §4.11 exactly as the plan lays it out (its own table order; seats in extra).
const planBody = [
  ...hexBytes("000d66f8a1010000 016b0c"),
  ...["$pageview", "$current_url", "https://ket.dev/pricing", "anon_7f3a", "signup_clicked"]
    .concat(["plan", "pro", "seats", "$os", "macOS", "$lib", "web"])
    .flatMap(lp),
  ...hexBytes("0211 01 019aa0f12c3d7e4f8a5b6c7d8e9fa0b1"),
  ...hexBytes("0308 01 02 08 05 09 0a 05 0b"),
  ...hexBytes("0409 02 00 01 01 05 04 01 05 05"),
  ...hexBytes(
    "051c 02 00 00 00 04 00 01 01 0140 01 02 02 01 dc0b 04 00 01 01 0140 01 06 01 07 03 06",
  ),
];
decode(
  "0100-plan-example",
  "02 §4.11 byte for byte, as the plan lays out the tables",
  frame(planBody, { count: 2 }),
);

// Minimal valid body: schema ev{k:int}, one event with anon "a" and k = 1.
const S = () => strings("ev", "k", "a");
const SCH = (ty = 0x03) => sec(0x04, [1, 0, 1, 1, ty]);
const REC = (value: Bytes = sv(1), head = 0) => [
  head,
  0,
  0,
  3,
  0,
  0,
  0,
  0x01,
  0x40,
  0x01,
  ...value,
];
const EV = (...recs: Bytes[]) => sec(0x05, [...uv(recs.length), ...recs.flat()]);
const ok = (...sections: Bytes[]) => frame(body(...sections));

decode(
  "0101-noncanonical",
  "Valid but non-canonical: non-minimal varints, superset schema with absent fields and spare presence bits, any-typed field, a key repeated in extra (first write wins), an unknown extension section",
  frame(
    body(
      strings("ev", "k", "a", "j", "x"),
      sec(0x04, [1, 0, 3, 1, 0x03, 3, 0xff, 4, 0x05]),
      sec(
        0x05,
        [
          2,
          // head=EXTRA, schema 0 (non-minimal), Δ=0x80 0x00, anon s2, fields k=1 and j=any "x"; extra {k: 9}
          0x02,
          0x80, 0x00, 0x80, 0x00, 3, 0, 0, 0, 0x01, 0x40, 0b1111_1011, 2, 0x05, 4, 1, 1, 0x03, 18,
          // no fields present, only x via presence bit 2: x = s4
          0x00, 0, 5, 3, 0, 0, 0, 0x00, 0x40, 0b0000_0100, 4,
        ],
      ),
      sec(0x90, [0xde, 0xad]),
    ),
    { count: 2 },
  ),
);

decode(
  "0102-non-finite-and-out-of-range",
  "NaN and Infinity floats and a timestamp past year 9999 decode as null with warnings",
  frame(
    body(
      strings("ev", "k", "a", "nan", "inf", "ts"),
      sec(0x04, [1, 0, 0]),
      sec(0x05, [
        1,
        0x02,
        0,
        0,
        3,
        0,
        0,
        0,
        0x01,
        0x40,
        3,
        3,
        0x04,
        ...f64(Number.NaN),
        4,
        0x04,
        ...f64(-Infinity),
        5,
        0x09,
        ...sv(253402300800000n - 1000n),
      ]),
    ),
  ),
);

const nested = (n: number): Bytes => (n === 0 ? [0x00] : [0x07, 1, ...nested(n - 1)]);
decode(
  "0103-depth-8",
  "Exactly 8 nested arrays below a top-level map are accepted",
  ok(S(), SCH(0xff), EV(REC(nested(8)))),
);

decode(
  "0104-context-shadowing",
  "A repeated context key keeps its first value; event properties shadow context keys",
  frame(
    body(
      strings("ev", "k", "ctx", "evt", "n", "a"),
      sec(0x03, [1, 3, 1, 0x05, 2, 1, 0x05, 3, 4, 0x03, 2]),
      sec(0x04, [1, 0, 1, 1, 0x05]),
      sec(0x05, [1, 0, 0, 0, 6, 0, 0, 1, 0x01, 0x40, 1, 3]),
    ),
  ),
);

// --- reject vectors -------------------------------------------------------------------------

const good = body(S(), SCH(), EV(REC()));
const set = (f: Uint8Array, at: number, v: number) => {
  const c = f.slice();
  c[at] = v;
  return c;
};

reject("0200-bad-magic", "Magic is not KPK", "invalid_frame", set(frame(good), 0, 0x4a));
reject("0201-version-2", "Version byte 2", "unsupported_wire_version", frame(good, { version: 2 }));
reject(
  "0202-codec-brotli",
  "Codec 4 (brotli) is reserved",
  "unsupported_codec",
  frame(good, { codec: 4 }),
);
reject(
  "0203-dict-flag",
  "DICT flag: no dictionaries are advertised",
  "unsupported_dict",
  frame(good, { flags: 0x01 }),
);
reject(
  "0204-reserved-flag",
  "Flag bit 3 is reserved",
  "invalid_frame",
  frame(good, { flags: 0x08 }),
);
reject("0205-zero-events", "event_count 0", "invalid_frame", frame(good, { count: 0 }));
reject(
  "0206-1001-events",
  "event_count over 1000",
  "batch_too_large",
  frame(good, { count: 1001 }),
);
reject(
  "0207-body-over-4mib",
  "body_len over 4 MiB",
  "body_too_large",
  frame(good, { bodyLen: 4 * 1024 * 1024 + 1 }),
);
reject("0208-short-header", "A truncated header", "invalid_frame", frame(good).slice(0, 20));
reject(
  "0209-body-len-mismatch",
  "body_len one more than the body",
  "invalid_frame",
  frame(good, { bodyLen: good.length + 1 }),
);
reject(
  "0210-count-mismatch",
  "Header event_count differs from the EVENTS count",
  "invalid_frame",
  frame(good, { count: 2 }),
);
reject(
  "0211-crc-mismatch",
  "CRC flag with a wrong CRC-32C",
  "invalid_frame",
  frame(good, { flags: 0x02, crc: 0x12345678 }),
);
reject(
  "0212-crc-missing",
  "CRC flag without the 4 CRC bytes",
  "invalid_frame",
  frame([], { flags: 0x02 }, [1, 2]),
);

const zeros = new Uint8Array(5 * 1024 * 1024);
reject(
  "0220-deflate-bomb",
  "5 MiB of zeros declared as 1000 bytes (deflate-raw)",
  "invalid_frame",
  frame([], { codec: 1, bodyLen: 1000 }, deflateRawSync(zeros, { level: 9 })),
);
reject(
  "0221-gzip-bomb",
  "5 MiB of zeros declared as 1000 bytes (gzip)",
  "invalid_frame",
  frame([], { codec: 2, bodyLen: 1000 }, gzipSync(zeros, { level: 9 })),
);
reject(
  "0222-zstd-bomb",
  "5 MiB of zeros declared as 1000 bytes (zstd)",
  "invalid_frame",
  frame([], { codec: 3, bodyLen: 1000 }, zstdCompressSync(zeros)),
);
const deflated = deflateRawSync(Uint8Array.from(good));
reject(
  "0223-deflate-truncated",
  "A deflate-raw stream cut short",
  "invalid_frame",
  frame(good, { codec: 1 }, deflated.subarray(0, deflated.length - 3)),
);

const body0 = (name: string, description: string, error: string, b: Bytes, count = 1) =>
  reject(name, description, error, frame(b, { count }));
body0(
  "0230-reserved-section",
  "Section 0x06 is reserved and critical",
  "unsupported_section",
  body(S(), sec(0x06, []), SCH(), EV(REC())),
);
body0(
  "0231-section-0",
  "Section type 0x00",
  "unsupported_section",
  body(sec(0x00, []), S(), SCH(), EV(REC())),
);
body0("0232-repeated-section", "STRINGS twice", "invalid_frame", body(S(), S(), SCH(), EV(REC())));
body0("0233-out-of-order", "SCHEMAS before STRINGS", "invalid_frame", body(SCH(), S(), EV(REC())));
body0("0234-no-schemas", "Required SCHEMAS missing", "invalid_frame", body(S(), EV(REC())));
body0(
  "0235-invalid-utf8",
  "A STRINGS entry that is not UTF-8",
  "invalid_frame",
  body(sec(0x01, [3, 2, 0x65, 0x76, 1, 0x6b, 1, 0xff]), SCH(), EV(REC())),
);
body0(
  "0236-value-tag-0x0b",
  "Value tag 0x0B is reserved",
  "unsupported_value",
  body(S(), SCH(0xff), EV(REC([0x0b]))),
);
body0(
  "0237-field-type-null",
  "Schema field type 0x00",
  "unsupported_value",
  body(S(), SCH(0x00), EV(REC([]))),
);
body0(
  "0238-65-fields",
  "A schema with 65 fields",
  "invalid_frame",
  body(S(), sec(0x04, [1, 0, 65, ...Array(65).fill([1, 0x03]).flat()]), EV(REC())),
);
body0(
  "0239-head-bit-6",
  "Event head bit 6 set",
  "invalid_frame",
  body(S(), SCH(), EV(REC(sv(1), 0x40))),
);
body0(
  "0240-string-ref",
  "String ref past the STRINGS table",
  "invalid_frame",
  body(S(), SCH(0x05), EV(REC([3]))),
);
body0(
  "0241-depth-9",
  "9 nested arrays below a top-level map",
  "invalid_frame",
  body(S(), SCH(0xff), EV(REC(nested(9)))),
);
body0(
  "0242-varint-11-bytes",
  "An 11-byte varint",
  "invalid_frame",
  body(S(), SCH(), EV(REC([...Array(10).fill(0x80), 0x00]))),
);
body0(
  "0243-varint-10th-byte",
  "A 10-byte varint whose last byte is over 0x01",
  "invalid_frame",
  body(S(), SCH(), EV(REC([...Array(9).fill(0xff), 0x02]))),
);
body0(
  "0244-count-over-remaining",
  "EVENTS count larger than the bytes left",
  "invalid_frame",
  body(S(), SCH(), sec(0x05, [0xff, 0x01])),
  255,
);
body0(
  "0245-trailing-event-bytes",
  "A byte after the last event",
  "invalid_frame",
  body(S(), SCH(), sec(0x05, [1, ...REC(), 0])),
);
body0(
  "0246-bool-byte",
  "A bool field byte other than 0/1",
  "invalid_frame",
  body(S(), SCH(0x10), EV(REC([2]))),
);
body0(
  "0247-identity-ref",
  "IDENTITY app_user ref past STRINGS",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [1, 9, 0])),
);
body0(
  "0248-uuid-ref",
  "A uuid value without a UUIDS section",
  "invalid_frame",
  body(S(), SCH(0x0a), EV(REC([0]))),
);
const big = "x".repeat(1024);
body0(
  "0249-output-budget",
  "300 refs to a 1 KiB string: one event's JSON passes 256 KiB",
  "invalid_frame",
  body(
    strings("ev", "k", "a", big),
    SCH(0xff),
    EV(REC([0x07, ...uv(300), ...Array(300).fill([0x05, 3]).flat()])),
  ),
);

// --- more decode and reject vectors (SPEC.md §3, §4 caps, review findings) -----------------

/** A body with an explicit base_ts. */
const bodyAt = (base: bigint, ...sections: Bytes[]): Bytes => [...le(base, 8), ...sections.flat()];

/** An event record with every ref spelled out; `rest` is presence, values and the optional tails. */
const rec = (
  o: {
    head?: number;
    schema?: number;
    delta?: number | bigint;
    anon?: number;
    app?: number;
    ses?: number;
    ctx?: number;
    uuid?: number;
  },
  rest: Bytes,
): Bytes => [
  o.head ?? 0,
  ...uv(o.schema ?? 0),
  ...uv(o.delta ?? 0),
  ...uv(o.anon ?? 3),
  ...uv(o.app ?? 0),
  ...uv(o.ses ?? 0),
  ...uv(o.ctx ?? 0),
  0x01,
  0x40,
  ...(o.uuid === undefined ? [] : uv(o.uuid)),
  ...rest,
];
const SCH0 = sec(0x04, [1, 0, 0]); // ev {} (zero fields)
const objNest = (n: number): Bytes => (n === 0 ? [0x00] : [0x08, 1, 1, ...objNest(n - 1)]);
const arrNest = (n: number): Bytes => (n === 0 ? [0x00] : [0x07, 1, ...arrNest(n - 1)]);
const withPad = (n: number): Bytes => sec(0x90, Array(n).fill(0)); // raises the 64x budget
const one = [0x01, ...sv(1)]; // presence and value of the one-field schema

decode(
  "0105-strings-65536",
  "65,536 STRINGS entries, the most a batch may hold",
  frame(
    body(
      sec(0x01, [...uv(65536), ...lp("ev"), ...lp("k"), ...lp("a"), ...Array(65533).fill(0)]),
      SCH(),
      EV(REC()),
    ),
  ),
);
decode(
  "0106-identity-token-4096",
  "An IDENTITY token of exactly 4096 ASCII bytes",
  frame(body(S(), SCH(), EV(REC()), sec(0x81, [1, 2, ...uv(4096), ...Array(4096).fill(0x61)]))),
);

body0(
  "0250-sdk-stats-truncated",
  "SDK_STATS whose only entry has no value",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x80, [1, 1, 0x03])),
);
body0(
  "0251-sdk-stats-key-ref",
  "SDK_STATS key past STRINGS",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x80, [1, 9, 0x00])),
);
body0(
  "0252-trailing-bytes-strings",
  "A byte after the last STRINGS entry",
  "invalid_frame",
  body(sec(0x01, [3, 2, 0x65, 0x76, 1, 0x6b, 1, 0x61, 0]), SCH(), EV(REC())),
);
body0(
  "0253-trailing-bytes-schemas",
  "A byte after the last schema",
  "invalid_frame",
  body(S(), sec(0x04, [1, 0, 1, 1, 0x03, 0]), EV(REC())),
);
body0(
  "0254-trailing-bytes-identity",
  "A byte after the last IDENTITY entry",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [1, 2, 1, 0x61, 0])),
);
body0(
  "0255-section-past-end",
  "A section length that runs past the end of the body",
  "invalid_frame",
  [...body(S(), SCH()), 0x05, 0x7f, 1],
);
body0("0256-body-7-bytes", "A body shorter than base_ts", "invalid_frame", [0, 0, 0, 0, 0, 0, 0]);
body0("0257-only-base-ts", "A body with base_ts and no section", "invalid_frame", le(1000, 8));
body0(
  "0258-ts-overflow",
  "base_ts 2^64-1 plus a ts_delta of 2 does not fit u64",
  "invalid_frame",
  bodyAt(2n ** 64n - 1n, S(), SCH(), EV(rec({ delta: 2 }, one))),
);
body0(
  "0259-schema-index",
  "Event schema index past SCHEMAS",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ schema: 5 }, one))),
);
body0(
  "0260-anon-ref",
  "anon ref past STRINGS",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ anon: 9 }, one))),
);
body0(
  "0261-app-user-ref",
  "app_user ref past STRINGS",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ app: 9 }, one))),
);
body0(
  "0262-session-ref",
  "session ref with no UUIDS section",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ ses: 1 }, one))),
);
body0(
  "0263-context-ref",
  "context ref with no CONTEXTS section",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ ctx: 1 }, one))),
);
body0(
  "0264-event-uuid-ref",
  "HAS_UUID with no UUIDS section",
  "invalid_frame",
  body(S(), SCH(), EV(rec({ head: 1, uuid: 0 }, one))),
);
body0(
  "0265-depth-9-objects",
  "9 nested objects below a top-level map (typed any field)",
  "invalid_frame",
  body(S(), SCH(0xff), EV(REC(objNest(9)))),
);
body0(
  "0266-depth-9-context",
  "9 nested arrays in a context",
  "invalid_frame",
  body(S(), sec(0x03, [1, 1, 1, ...arrNest(9)]), SCH(), EV(REC())),
);
body0(
  "0267-depth-9-extra",
  "9 nested arrays in extra",
  "invalid_frame",
  body(S(), SCH0, EV(rec({ head: 2 }, [1, 1, ...arrNest(9)]))),
);
body0(
  "0268-depth-9-set",
  "9 nested arrays in set",
  "invalid_frame",
  body(S(), SCH0, EV(rec({ head: 4 }, [1, 1, ...arrNest(9)]))),
);
body0(
  "0269-depth-9-set-once",
  "9 nested arrays in set_once",
  "invalid_frame",
  body(S(), SCH0, EV(rec({ head: 8 }, [1, 1, ...arrNest(9)]))),
);
for (const [n, ty] of [
  ["0270", 0x01],
  ["0271", 0x02],
  ["0272", 0x0b],
  ["0273", 0x11],
] as const)
  body0(
    `${n}-field-type-0x${ty.toString(16).padStart(2, "0")}`,
    `Schema field type 0x${ty.toString(16).padStart(2, "0")}`,
    "unsupported_value",
    body(S(), SCH(ty), EV(REC([]))),
  );
body0(
  "0274-nested-tag-0xff",
  "Tag 0xFF (field-only `any`) inside an array",
  "unsupported_value",
  body(S(), SCH(0xff), EV(REC([0x07, 1, 0xff, 0x00]))),
);
body0(
  "0275-inline-invalid-utf8",
  "An inline string (0x06) that is not UTF-8",
  "invalid_frame",
  body(S(), SCH(0x06), EV(REC([2, 0xff, 0xfe]))),
);
body0(
  "0276-uuids-count",
  "UUIDS count 2 with room for one uuid",
  "invalid_frame",
  body(S(), sec(0x02, [2, ...Array(16).fill(1)]), SCH(), EV(REC())),
);
body0(
  "0277-contexts-count",
  "CONTEXTS count past the bytes left",
  "invalid_frame",
  body(S(), sec(0x03, [9, 0]), SCH(), EV(REC())),
);
body0(
  "0278-identity-count",
  "IDENTITY count past the bytes left",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [5, 2, 1, 0x61])),
);
const refs = (n: number): Bytes => [0x07, ...uv(n), ...Array(n).fill([0x05, 3]).flat()];
body0(
  "0279-batch-budget",
  "3 events of 200 refs to a 1 KiB string: each under 256 KiB, together over 64 x body_len",
  "invalid_frame",
  body(strings("ev", "k", "a", big), SCH(0xff), EV(REC(refs(200)), REC(refs(200)), REC(refs(200)))),
  3,
);
body0(
  "0280-context-budget",
  "A context of 80 refs to a 4 KiB string passes 256 KiB although the batch is within 64 x body_len",
  "invalid_frame",
  body(
    strings("ev", "k", "a", "y".repeat(4096)),
    sec(0x03, [1, 1, 1, ...refs(80)]),
    SCH(),
    EV(REC()),
    withPad(8192),
  ),
);
body0(
  "0281-strings-65537",
  "65,537 STRINGS entries",
  "invalid_frame",
  body(
    sec(0x01, [...uv(65537), ...lp("ev"), ...lp("k"), ...lp("a"), ...Array(65534).fill(0)]),
    SCH(),
    EV(REC()),
  ),
);
body0(
  "0282-contexts-over-events",
  "2 contexts for 1 event",
  "invalid_frame",
  body(S(), sec(0x03, [2, 0, 0]), SCH(), EV(REC())),
);
body0(
  "0283-identity-over-events",
  "2 IDENTITY entries for 1 event",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [2, 2, 1, 0x61, 2, 1, 0x62])),
);
body0(
  "0284-identity-token-4097",
  "An IDENTITY token of 4097 bytes",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [1, 2, ...uv(4097), ...Array(4097).fill(0x61)])),
);
body0(
  "0285-identity-token-not-utf8",
  "An IDENTITY token that is not UTF-8 (tokens are ASCII)",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [1, 2, 2, 0xff, 0xfe])),
);
body0(
  "0286-identity-token-non-ascii",
  "An IDENTITY token that is UTF-8 but not ASCII",
  "invalid_frame",
  body(S(), SCH(), EV(REC()), sec(0x81, [1, 2, 2, 0xc3, 0xa9])),
);

// A compressed stream must end exactly at the end of the data and yield body_len bytes.
const halfA = Uint8Array.from(good.slice(0, 40));
const halfB = Uint8Array.from(good.slice(40));
const goodU8 = Uint8Array.from(good);
const cat = (...parts: Uint8Array[]) => Uint8Array.from(parts.flatMap((x) => [...x]));
const streams = [
  ["deflate", 1, (b: Uint8Array) => deflateRawSync(b), 290],
  ["gzip", 2, (b: Uint8Array) => gzipSync(b), 294],
  ["zstd", 3, (b: Uint8Array) => zstdCompressSync(b), 298],
] as const;
for (const [name, codec, comp, n] of streams) {
  const stream = comp(goodU8);
  const hdr = { codec, bodyLen: good.length };
  reject(
    `0${n}-${name}-trailing-garbage`,
    `A ${name} stream followed by 8 bytes of garbage`,
    "invalid_frame",
    frame([], hdr, cat(stream, te.encode("garbage!"))),
  );
  reject(
    `0${n + 1}-${name}-second-member`,
    `The body split over two ${name} members: each decodes on its own, the second is trailing`,
    "invalid_frame",
    frame([], hdr, cat(comp(halfA), comp(halfB))),
  );
  reject(
    `0${n + 2}-${name}-empty-member`,
    `A ${name} stream followed by an empty member`,
    "invalid_frame",
    frame([], hdr, cat(stream, comp(new Uint8Array(0)))),
  );
  reject(
    `0${n + 3}-${name}-short`,
    `A valid ${name} stream whose output is one byte short of body_len`,
    "invalid_frame",
    frame([], { codec, bodyLen: good.length + 1 }, stream),
  );
}

// --- write ----------------------------------------------------------------------------------

mkdirSync(dir, { recursive: true });
for (const f of readdirSync(dir)) if (/^\d{4}-.*\.(json|kpk)$/.test(f)) rmSync(join(dir, f));
for (const [name, [json, kpk]] of out) {
  writeFileSync(join(dir, `${name}.json`), stringify(json));
  writeFileSync(join(dir, `${name}.kpk`), kpk);
}
console.log(`wrote ${out.size} vectors to ${dir}`);
