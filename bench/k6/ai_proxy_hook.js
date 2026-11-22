// AI proxy added latency with a trivial sync hook (04 §19 AI3, §7.4: "≤ 15 ms p99 with a trivial sync hook").
// Never run in CI; see README.md. Same request as ai_proxy_mock.js, but MODEL is an alias whose environment has a
// deployed `ai.onRequest.initialPickModel` handler that returns undefined (keeps the requested model), so every
// request pays one sync invoke. Ket's own time comes from the `server-timing: ket;dur=<ms>` header.
import http from "k6/http";
import { Trend } from "k6/metrics";

const BASE = `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1`;
const KEY = __ENV.KET_KEY || "";
// an alias mapped to an openai/openrouter provider pointing at the mock (ai_aliases.set_targets)
const MODEL = __ENV.MODEL || "bench";
const BODY_BYTES = Number(__ENV.BODY_BYTES || 32768);
const rate = Number(__ENV.RATE || 1000);

const overhead = new Trend("ket_overhead_ms", true);

export const options = {
  scenarios: {
    ai_hook: {
      executor: "constant-arrival-rate",
      rate,
      timeUnit: "1s",
      duration: __ENV.DURATION || "5m",
      preAllocatedVUs: Number(__ENV.VUS || 200),
      maxVUs: Number(__ENV.MAX_VUS || 2000),
    },
  },
  thresholds: {
    // AI3: 2 ms p50 / 15 ms p99 added with one trivial sync hook (warm)
    ket_overhead_ms: ["p(50)<2", "p(99)<15"],
    http_req_failed: ["rate==0"],
  },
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
