// First-chunk overhead of a `custom` provider stream (04 §19 AI24): one convertStream invoke, no batching wait.
// Never run in CI; see README.md. Holds STREAMS concurrent streams (the AI25 load) of a custom provider with
// supports_stream (bench/ai_custom_stream/mock_convert.js) and records Ket's time before the first byte from
// `server-timing: ket;dur=<ms>` (convertRequest included) and the TTFB against TARGET=direct (the mock's own
// stream). k6 cannot see the first data chunk, so the first convertStream call is measured by
// bench/ai_custom_stream/run.exs (first_chunk_ms). Custom providers are outside the P10/AI5 gates (04 §4.4).
import http from "k6/http";
import { Trend } from "k6/metrics";

const TARGET = __ENV.TARGET || "ket";
const KEY = __ENV.KET_KEY || "";
const CHUNKS = Number(__ENV.CHUNKS || 100);
const CHUNK_MS = Number(__ENV.CHUNK_MS || 100);
const MODEL = __ENV.MODEL || `mockc/m;chunks=${CHUNKS};chunk_ms=${CHUNK_MS}`;
const streams = Number(__ENV.STREAMS || 250);

const ttfb = new Trend("ket_ttfb_ms", true);
const overhead = new Trend("ket_ttft_overhead_ms", true);

export const options = {
  scenarios: {
    streams: { executor: "constant-vus", vus: streams, duration: __ENV.DURATION || "10m" },
  },
  // AI24: 2 ms p50 / 15 ms p99 over the passthrough TTFB (compare ket_ttfb_ms with the TARGET=direct run)
  thresholds:
    TARGET === "ket"
      ? { ket_ttft_overhead_ms: ["p(50)<2", "p(99)<15"], http_req_failed: ["rate==0"] }
      : { http_req_failed: ["rate==0"] },
};

const url =
  TARGET === "direct"
    ? `${__ENV.MOCK_URL || "http://127.0.0.1:19400"}/custom/generate`
    : `${__ENV.KET_URL || "http://127.0.0.1:8080"}/ai/v1/chat/completions`;

const body =
  TARGET === "direct"
    ? JSON.stringify({ model: MODEL.split("/").slice(1).join("/"), input: "hi", stream: true })
    : JSON.stringify({ model: MODEL, stream: true, messages: [{ role: "user", content: "hi" }] });

export function setup() {
  if (TARGET === "ket" && !KEY)
    throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const res = http.post(url, body, {
    headers: { "content-type": "application/json", authorization: `Bearer ${KEY}` },
    timeout: "600s",
  });
  ttfb.add(res.timings.waiting);
  const m = /ket;dur=([0-9.]+)/.exec(res.headers["Server-Timing"] || "");
  if (m) overhead.add(Number(m[1]));
}
