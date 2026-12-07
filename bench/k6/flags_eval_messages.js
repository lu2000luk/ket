// F17 (05 §15): the time in-app eligibility adds to `POST /f/v1/evaluate` (`include: ["messages"]`). Never run in
// CI; see README.md. MODE=messages (default) asks for messages, MODE=flags sends the same request without them, so
// the two runs compare (budget: +0.1 ms p50, +0.3 ms p99).
import http from "k6/http";
import { Trend } from "k6/metrics";

const BASE = __ENV.KET_URL || "http://127.0.0.1:8080";
const KEY = __ENV.KET_KEY || "";
const MODE = __ENV.MODE || "messages";
const USERS = Number(__ENV.USERS || 10000);
const rate = Number(__ENV.RATE || 2000);

const evalMs = new Trend("ket_eval_ms", true);

export const options = {
  scenarios: {
    evaluate: {
      executor: "constant-arrival-rate",
      rate,
      timeUnit: "1s",
      duration: __ENV.DURATION || "5m",
      preAllocatedVUs: Number(__ENV.VUS || 100),
      maxVUs: Number(__ENV.MAX_VUS || 1000),
    },
  },
  thresholds: { http_req_failed: ["rate==0"] },
};

export function setup() {
  if (!KEY) throw new Error("set KET_KEY to a ket_sk_ key of the bench environment");
}

export default function () {
  const user = `bench-${Math.floor(Math.random() * USERS)}`;
  const body = JSON.stringify({
    context: { user: { appId: user, props: { plan: "free" } }, ctx: { path: "/billing" } },
    exposures: "none",
    ...(MODE === "messages" ? { include: ["messages"] } : {}),
  });
  const res = http.post(`${BASE}/f/v1/evaluate`, body, {
    headers: { "content-type": "application/json", authorization: `Bearer ${KEY}` },
  });
  evalMs.add(res.timings.waiting);
}
