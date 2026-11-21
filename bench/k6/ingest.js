// Ingest load test (02 §16 I1 and I2). One scenario per run, chosen by SCENARIO=packed|json.
// Never run in CI by default; see bench/k6/README.md for the command and the reference hardware.
import http from "k6/http";
import { Counter } from "k6/metrics";

const BASE = __ENV.KET_URL || "http://127.0.0.1:8080";
// sk keys round-robin: one sk is limited to 20,000 ev/s (02 §6.3), I1 needs 100,000 ev/s
const KEYS = (__ENV.KET_KEYS || "").split(",").filter(Boolean);
const SCENARIO = __ENV.SCENARIO || "packed";
const FIXTURES = __ENV.KET_FIXTURES || "../fixtures/out";
const DURATION = __ENV.DURATION || "5m";

const packed = SCENARIO === "packed";
const frame = packed ? open(`${FIXTURES}/packed-50.bin`, "b") : null;
const jsonBody = packed ? null : open(`${FIXTURES}/json-1.json`);

// I1: 100k ev/s at 50 ev/req = 2,000 req/s. I2: 15,000 req/s of 1 event.
const rate = Number(__ENV.RATE || (packed ? 2000 : 15000));

const shed = new Counter("ket_shed_503");

export const options = {
  scenarios: {
    ingest: {
      executor: "constant-arrival-rate",
      rate,
      timeUnit: "1s",
      duration: DURATION,
      preAllocatedVUs: Number(__ENV.VUS || 200),
      maxVUs: Number(__ENV.MAX_VUS || 2000),
    },
  },
  thresholds: {
    // I1: p50 2 ms, p99 10 ms. I2: p99 8 ms.
    http_req_duration: packed ? ["p(50)<2", "p(99)<10"] : ["p(99)<8"],
    // 503 only above the WAL threshold (02 §6.3): any 503 or 429 during the run is a failure
    ket_shed_503: ["count==0"],
    http_req_failed: ["rate==0"],
  },
};

export function setup() {
  if (KEYS.length === 0) throw new Error("set KET_KEYS to one or more sk_ keys (comma separated)");
}

let seq = 0;

export default function () {
  const key = KEYS[(__VU + seq) % KEYS.length];
  const params = { headers: { Authorization: `Bearer ${key}` }, tags: { scenario: SCENARIO } };
  let res;
  if (packed) {
    // a fresh batch_id per request, or the edge answers duplicates from its dedup cache (02 §6.7)
    const buf = new Uint8Array(frame.slice(0));
    buf.set(
      [
        __VU & 255,
        (__VU >> 8) & 255,
        seq & 255,
        (seq >> 8) & 255,
        (seq >> 16) & 255,
        (seq >> 24) & 255,
      ],
      8,
    );
    for (let i = 14; i < 24; i++) buf[i] = (Math.random() * 256) | 0;
    buf[14] = (buf[14] & 0x0f) | 0x70; // uuid v7 version nibble
    params.headers["Content-Type"] = "application/vnd.ket.kpk";
    res = http.post(`${BASE}/i/v1/batch`, buf.buffer, params);
  } else {
    params.headers["Content-Type"] = "application/json";
    res = http.post(`${BASE}/i/v1/e`, jsonBody, params);
  }
  seq += 1;
  if (res.status === 503 || res.status === 429) shed.add(1);
}
