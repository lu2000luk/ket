// AI proxy added latency of a `custom` provider, non-streamed (04 §19 AI23). Never run in CI; see README.md.
// Two sync invokes per request (convertRequest + convertResponse of bench/ai_custom_stream/mock_convert.js against
// the mock's /custom/generate wire format), 32 KB bodies. Ket's own time, script time included, comes from the
// `server-timing: ket;dur=<ms>` header. Custom providers are outside the P9/AI1 gates (04 §4.4).
import http from "k6/http";
import { Trend } from "k6/metrics";

const BASE = `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1`;
const KEY = __ENV.KET_KEY || "";
// a direct model with access on (ai_direct_models.set) of a custom provider (slug mockc) pointing at the mock
const MODEL = __ENV.MODEL || "mockc/m";
const BODY_BYTES = Number(__ENV.BODY_BYTES || 32768);
const rate = Number(__ENV.RATE || 1000);

const overhead = new Trend("ket_overhead_ms", true);

export const options = {
  scenarios: {
    ai: {
      executor: "constant-arrival-rate",
      rate,
      timeUnit: "1s",
      duration: __ENV.DURATION || "5m",
      preAllocatedVUs: Number(__ENV.VUS || 200),
      maxVUs: Number(__ENV.MAX_VUS || 2000),
    },
  },
  // AI23: 1k req/s per workerd process, 4 ms p50 / 30 ms p99 added
  thresholds: { ket_overhead_ms: ["p(50)<4", "p(99)<30"], http_req_failed: ["rate==0"] },
};

const filler = "x".repeat(Math.max(BODY_BYTES - 200, 0));
const body = JSON.stringify({ model: MODEL, messages: [{ role: "user", content: filler }] });

export function setup() {
  if (!KEY) throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const res = http.post(`${BASE}/chat/completions`, body, {
    headers: { "content-type": "application/json", authorization: `Bearer ${KEY}` },
  });
  const m = /ket;dur=([0-9.]+)/.exec(res.headers["Server-Timing"] || "");
  if (m) overhead.add(Number(m[1]));
}
