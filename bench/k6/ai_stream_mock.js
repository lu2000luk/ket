// AI proxy TTFT overhead, streamed passthrough (01 §11.1 P10, 04 §19 AI5, AI9). Never run in CI; see README.md.
// Holds STREAMS concurrent streams of CHUNKS chunks at CHUNK_MS each (mock knobs on the model id) and records Ket's
// time before the first byte from `server-timing: ket;dur=<ms>`; TARGET=direct streams from the mock for the
// TTFB delta.
import http from "k6/http";
import { Trend } from "k6/metrics";

const TARGET = __ENV.TARGET || "ket";
const BASE =
  TARGET === "direct"
    ? __ENV.MOCK_URL || "http://127.0.0.1:19400/v1"
    : `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1`;
const KEY = __ENV.KET_KEY || "";
const CHUNKS = Number(__ENV.CHUNKS || 100);
const CHUNK_MS = Number(__ENV.CHUNK_MS || 100);
// the direct model must be enabled with these knobs in its id, e.g. mock/gpt;chunks=100;chunk_ms=100
const MODEL = __ENV.MODEL || `mock/gpt;chunks=${CHUNKS};chunk_ms=${CHUNK_MS}`;
const streams = Number(__ENV.STREAMS || 10000);

const overhead = new Trend("ket_ttft_overhead_ms", true);

export const options = {
  scenarios: {
    streams: {
      executor: "constant-vus",
      vus: streams,
      duration: __ENV.DURATION || "10m",
    },
  },
  thresholds:
    TARGET === "ket"
      ? {
          // P10: 1 ms p50 / 5 ms p99 TTFT overhead; AI5 tightens it to 0.5 / 3 ms
          ket_ttft_overhead_ms: ["p(50)<1", "p(99)<5"],
          http_req_failed: ["rate==0"],
        }
      : { http_req_failed: ["rate==0"] },
};

const body = JSON.stringify({
  model: TARGET === "direct" ? MODEL.split("/").slice(1).join("/") : MODEL,
  stream: true,
  messages: [{ role: "user", content: "hi" }],
});

export function setup() {
  if (TARGET === "ket" && !KEY)
    throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const res = http.post(`${BASE}/chat/completions`, body, {
    headers: { "content-type": "application/json", authorization: `Bearer ${KEY}` },
    timeout: "600s",
  });
  const m = /ket;dur=([0-9.]+)/.exec(res.headers["Server-Timing"] || "");
  if (m) overhead.add(Number(m[1]));
}
