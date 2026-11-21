// Writes the ingest load-test fixtures (02 §16 I1/I2): `node bench/fixtures/gen_ingest.ts [outDir]`.
//   packed-50.bin  one KPK frame, 50 realistic web events, deflate-raw, no CRC (k6 rewrites the batch_id per request)
//   json-1.json    one JSON event for POST /i/v1/e
// Events mimic the web SDK: a page/track mix, a 2 KB-ish context, ~12 properties, identified half the time.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { deflateRawSync } from "node:zlib";
import {
  CODEC_DEFLATE_RAW,
  encodeBody,
  encodeFrame,
  type KpkEvent,
} from "../../packages/wire/src/index.ts";

const out = process.argv[2] ?? join(import.meta.dirname, "out");
const T0 = 1795168800000;
const NAMES = [
  "$pageview",
  "button_click",
  "checkout_started",
  "item_viewed",
  "search",
  "signup_completed",
];
const uuid = (n: number) => `019aa0f1-2c3d-7e4f-8a5b-${n.toString(16).padStart(12, "0")}`;

const context = {
  lib: "ket-js",
  lib_version: "1.0.0",
  page: {
    url: "https://shop.example.com/products/42?utm_source=newsletter",
    path: "/products/42",
    referrer: "https://www.google.com/",
  },
  device: {
    type: "desktop",
    screen: [2560, 1440],
    viewport: [1440, 900],
    language: "en-US",
    tz: "Europe/Rome",
  },
  ua: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36",
};

const event = (i: number): KpkEvent => ({
  event: NAMES[i % NAMES.length] as string,
  ts: T0 + i * 37,
  anonymous_id: uuid(1000 + (i % 20)),
  app_user_id: i % 2 === 0 ? `user_${i % 20}` : null,
  session_id: uuid(5000 + (i % 7)),
  context,
  consent: 0x4001,
  properties: {
    plan: "pro",
    price: 19.99 + (i % 5),
    currency: "EUR",
    items: 1 + (i % 4),
    sku: `SKU-${i % 200}`,
    category: ["shoes", "shirts", "hats"][i % 3],
    coupon: null,
    first_visit: i % 9 === 0,
    scroll_depth: (i * 7) % 100,
    experiment: "checkout_v2",
    variant: i % 2 ? "a" : "b",
    $ket_ab: 1,
  },
});

mkdirSync(out, { recursive: true });
const events = Array.from({ length: 50 }, (_, i) => event(i));
const body = encodeBody({ events });
const frame = encodeFrame(body, {
  batchId: "019aa0f1-2c3d-7a11-9b22-334455667788",
  sentAt: T0 + 5000,
  eventCount: events.length,
  codec: CODEC_DEFLATE_RAW,
  data: deflateRawSync(body, { level: 6 }),
});
writeFileSync(join(out, "packed-50.bin"), frame);

const e = event(0);
writeFileSync(
  join(out, "json-1.json"),
  JSON.stringify({
    event: e.event,
    anonymous_id: e.anonymous_id,
    user_id: e.app_user_id,
    ts: new Date(T0).toISOString(),
    context: e.context,
    properties: e.properties,
  }),
);
console.log(`wrote ${out}/packed-50.bin (${frame.length} bytes) and json-1.json`);
