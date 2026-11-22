// AI proxy added latency, non-streamed passthrough (01 §11.1 P9, 04 §19 AI1). Never run in CI; see README.md.
// TARGET=ket (default) measures Ket's own time from the `server-timing: ket;dur=<ms>` response header and the full
// request time; TARGET=direct sends the same requests straight to the mock so the two runs can be compared.
import http from "k6/http";
import { Trend } from "k6/metrics";

const TARGET = __ENV.TARGET || "ket";
const BASE =
  TARGET === "direct"
    ? __ENV.MOCK_URL || "http://127.0.0.1:19400/v1"
    : `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1`;
const KEY = __ENV.KET_KEY || "";
// a direct model with access on (ai_direct_models.set) of an openai/openrouter provider pointing at the mock
const MODEL = __ENV.MODEL || "mock/gpt";
const BODY_BYTES = Number(__ENV.BODY_BYTES || 32768);
const rate = Number(__ENV.RATE || 2500);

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
  thresholds:
    TARGET === "ket"
      ? {
          // P9: 2 ms p50 / 10 ms p99 added; AI1 tightens it to 0.8 / 3 ms
          ket_overhead_ms: ["p(50)<2", "p(99)<10"],
          http_req_failed: ["rate==0"],
        }
      : { http_req_failed: ["rate==0"] },
};

const filler = "x".repeat(Math.max(BODY_BYTES - 200, 0));
const body = JSON.stringify({
  model: TARGET === "direct" ? MODEL.split("/").slice(1).join("/") : MODEL,
  messages: [{ role: "user", content: filler }],
});

export function setup() {
  if (TARGET === "ket" && !KEY)
    throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const res = http.post(`${BASE}/chat/completions`, body, {
    headers: { "content-type": "application/json", authorization: `Bearer ${KEY}` },
  });
  const timing = res.headers["Server-Timing"] || "";
  const m = /ket;dur=([0-9.]+)/.exec(timing);
  if (m) overhead.add(Number(m[1]));
}
