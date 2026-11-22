// AI response cache hits (04 §19 AI12: 10k req/s, p50 0.4 ms / p99 3 ms from L1). Never run in CI; see README.md.
// Every request carries `ket-cache: on` and the same body, so after the first one the mock is never called and the
// whole request time is Ket's. `ket_cache_hit_ms` reads `server-timing: ket;dur=<ms>` of the hits only.
import http from "k6/http";
import { Rate, Trend } from "k6/metrics";

const BASE = `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1`;
const KEY = __ENV.KET_KEY || "";
const MODEL = __ENV.MODEL || "mock/gpt";
const BODY_BYTES = Number(__ENV.BODY_BYTES || 4096);
const rate = Number(__ENV.RATE || 10000);

const hitTime = new Trend("ket_cache_hit_ms", true);
const hits = new Rate("ket_cache_hits");

export const options = {
  scenarios: {
    hit: {
      executor: "constant-arrival-rate",
      rate,
      timeUnit: "1s",
      duration: __ENV.DURATION || "5m",
      preAllocatedVUs: Number(__ENV.VUS || 200),
      maxVUs: Number(__ENV.MAX_VUS || 2000),
    },
  },
  thresholds: {
    ket_cache_hit_ms: ["p(50)<0.4", "p(99)<3"],
    ket_cache_hits: ["rate>0.99"],
    http_req_failed: ["rate==0"],
  },
};

const body = JSON.stringify({
  model: MODEL,
  messages: [{ role: "user", content: "x".repeat(Math.max(BODY_BYTES - 100, 0)) }],
});

export function setup() {
  if (!KEY) throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const res = http.post(`${BASE}/chat/completions`, body, {
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${KEY}`,
      "ket-cache": "on;ttl=3600",
    },
  });
  const hit = res.headers["Ket-Cache"] === "hit";
  hits.add(hit);
  const m = /ket;dur=([0-9.]+)/.exec(res.headers["Server-Timing"] || "");
  if (hit && m) hitTime.add(Number(m[1]));
}
